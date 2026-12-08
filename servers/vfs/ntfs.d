module servers.vfs.ntfs;

import abi.native : Result;
import drivers.block.device : BlockDevice;
import servers.vfs.volume;

/** Bounded read-only NTFS 3.x reader. Repairs FILE record update sequences and
 * handles resident data, nonresident run lists and sparse/initialized regions.
 * Directory lookup scans allocated MFT records and checks FILE_NAME parents.
 * This bootstrap implementation favors a small parser over an index cache;
 * attribute lists, compression, encryption and reparse points are unsupported.
 */
struct Ntfs
{
    private Volume volume;
    private uint clusterBytes, recordBytes;
    private ulong totalSectors;
    private bool mounted;

    private struct Stream
    {
        ubyte[1024] runs;
        size_t runBytes;
        ulong bytes, initialized;
    }
    private Stream mft;

    Result mount(BlockDevice device, ulong start = 0, ulong sectors = 0) @nogc nothrow
    {
        this = Ntfs.init;
        auto result = volume.attach(device, start, sectors);
        if (result != Result.ok)
            return result;
        ubyte[512] boot;
        result = volume.read(0, boot[]);
        if (result != Result.ok)
            return result;
        if (boot[3 .. 11] != cast(const(ubyte)[]) "NTFS    " || le16(boot[], 11) != 512
                || boot[510] != 0x55 || boot[511] != 0xaa || boot[13] == 0
                || boot[13] > 128 || (boot[13] & (boot[13] - 1)))
            return Result.invalid;
        totalSectors = le64(boot[], 40);
        clusterBytes = boot[13] * 512;
        int recordSize = cast(byte) boot[64];
        if (recordSize < 0)
        {
            if (recordSize < -12 || recordSize > -9)
                return Result.unsupported;
            recordBytes = 1U << -recordSize;
        }
        else
            recordBytes = recordSize * clusterBytes;
        if (totalSectors == 0 || totalSectors > volume.sectors
                || recordBytes < 512 || recordBytes > 4096 || recordBytes % 512)
            return Result.invalid;
        volume.sectors = totalSectors;
        ulong first = le64(boot[], 48);
        if (first >= totalSectors / boot[13])
            return Result.invalid;
        ubyte[4096] record;
        result = volume.read(first * clusterBytes, record[0 .. recordBytes]);
        if (result != Result.ok)
            return result;
        result = fixup(record[0 .. recordBytes]);
        if (result != Result.ok)
            return result;
        const(ubyte)[] attribute;
        result = findAttribute(record[0 .. recordBytes], 0x80, attribute);
        if (result != Result.ok)
            return result;
        if (attribute[8] != 1)
            return Result.invalid;
        result = stream(attribute, mft);
        if (result != Result.ok)
            return result;
        if (mft.bytes % recordBytes || mft.bytes / recordBytes > 1_048_576
                || mft.bytes < 16 * recordBytes)
            return Result.unsupported;
        mounted = true;
        // $Volume's flags are the minimum mount gate for a reader without log replay.
        result = readRecord(3, record[]);
        if (result == Result.ok)
            result = findAttribute(record[0 .. recordBytes], 0x70, attribute);
        if (result == Result.ok)
        {
            const(ubyte)[] value;
            result = resident(attribute, value);
            if (result == Result.ok)
            {
                if (value.length < 12 || value[8] != 3 || value[9] > 1)
                    result = Result.unsupported;
                else if (le16(value, 10) != 0)
                    result = Result.busy;
            }
        }
        if (result != Result.ok)
            mounted = false;
        return result;
    }

    ulong endSector() const @nogc nothrow
    {
        return volume.start + totalSectors;
    }

    private Result fixup(ubyte[] record) @nogc nothrow
    {
        if (record[0 .. 4] != cast(const(ubyte)[]) "FILE")
            return Result.invalid;
        uint offset = le16(record, 4), entries = le16(record, 6);
        uint used = le32(record, 24), allocated = le32(record, 28);
        if (entries != recordBytes / 512 + 1 || offset < 42 || (offset & 1)
                || offset > 510 || entries * 2 > 510 - offset
                || used > recordBytes || used < 48 || allocated != recordBytes
                || le16(record, 20) < offset + entries * 2 || le16(record, 20) > used
                || le64(record, 32) != 0)
            return Result.invalid;
        ushort sequence = le16(record, offset);
        foreach (index; 1 .. entries)
        {
            uint tail = index * 512 - 2;
            if (le16(record, tail) != sequence)
                return Result.invalid;
            record[tail] = record[offset + index * 2];
            record[tail + 1] = record[offset + index * 2 + 1];
        }
        return Result.ok;
    }

    private static Result findAttribute(const(ubyte)[] record, uint type,
            out const(ubyte)[] attribute) @nogc nothrow
    {
        attribute = null;
        uint used = le32(record, 24);
        for (size_t at = le16(record, 20); at < used; )
        {
            if (used - at < 4)
                return Result.invalid;
            uint kind = le32(record, at);
            if (kind == uint.max)
                return attribute.length ? Result.ok : Result.notFound;
            if (used - at < 16)
                return Result.invalid;
            uint bytes = le32(record, at + 4);
            uint minimum = record[at + 8] == 0 ? 24 : 64;
            if (record[at + 8] > 1 || bytes < minimum || (bytes & 7) || bytes > used - at)
                return Result.invalid;
            if (kind == 0x20 || kind == 0xc0)
                return Result.unsupported;
            if (kind == type && record[at + 9] == 0)
            {
                if (attribute.length || (le16(record, at + 12) & ~0x8000U) != 0)
                    return Result.unsupported;
                attribute = record[at .. at + bytes];
            }
            at += bytes;
        }
        return Result.invalid;
    }

    private static Result resident(const(ubyte)[] attribute,
            out const(ubyte)[] value) @nogc nothrow
    {
        value = null;
        if (attribute[8] != 0)
            return Result.unsupported;
        uint bytes = le32(attribute, 16), start = le16(attribute, 20);
        if (start < 24 || start > attribute.length || bytes > attribute.length - start)
            return Result.invalid;
        value = attribute[start .. start + bytes];
        return Result.ok;
    }

    private Result stream(const(ubyte)[] attribute, out Stream result) @nogc nothrow
    {
        result = Stream.init;
        uint start = le16(attribute, 32);
        if (attribute[8] != 1 || le64(attribute, 16) != 0 || le16(attribute, 34) != 0
                || start < 64 || start >= attribute.length || attribute.length - start > result.runs.length)
            return Result.unsupported;
        result.bytes = le64(attribute, 48);
        result.initialized = le64(attribute, 56);
        if (result.initialized > result.bytes || result.bytes > totalSectors * 512)
            return Result.invalid;
        result.runBytes = attribute.length - start;
        foreach (index; 0 .. result.runBytes)
            result.runs[index] = attribute[start + index];
        // Validate the whole run list before exposing file content to the caller.
        ulong logical, physical;
        bool sparse;
        size_t at;
        long lcn;
        while (at < result.runBytes && result.runs[at])
        {
            ulong count;
            auto status = run(result.runs[0 .. result.runBytes], at, lcn, count, physical, sparse);
            if (status != Result.ok || count > ulong.max - logical)
                return Result.invalid;
            logical += count;
        }
        if (at >= result.runBytes || logical != le64(attribute, 24) + 1
                || logical < (result.bytes + clusterBytes - 1) / clusterBytes)
            return Result.invalid;
        return Result.ok;
    }

    private Result run(const(ubyte)[] runs, ref size_t at, ref long lcn,
            out ulong count, out ulong physical, out bool sparse) @nogc nothrow
    {
        count = physical = 0;
        sparse = false;
        if (at >= runs.length)
            return Result.invalid;
        uint header = runs[at++], lengthBytes = header & 15, offsetBytes = header >> 4;
        if (lengthBytes == 0 || lengthBytes > 8 || offsetBytes > 8
                || lengthBytes + offsetBytes > runs.length - at)
            return Result.invalid;
        foreach (index; 0 .. lengthBytes)
            count |= cast(ulong) runs[at++] << (index * 8);
        if (count == 0)
            return Result.invalid;
        sparse = offsetBytes == 0;
        if (!sparse)
        {
            ulong encoded;
            foreach (index; 0 .. offsetBytes)
                encoded |= cast(ulong) runs[at++] << (index * 8);
            if (offsetBytes < 8 && (encoded & (1UL << (offsetBytes * 8 - 1))))
                encoded |= ulong.max << (offsetBytes * 8);
            long delta = cast(long) encoded;
            if ((delta > 0 && lcn > long.max - delta) || (delta < 0 && lcn < long.min - delta))
                return Result.invalid;
            lcn += delta;
            ulong capacity = totalSectors / (clusterBytes / 512);
            if (lcn < 0 || cast(ulong) lcn >= capacity || count > capacity - cast(ulong) lcn)
                return Result.invalid;
            physical = cast(ulong) lcn;
        }
        return Result.ok;
    }

    private Result readStream(ref Stream data, ulong offset, ubyte[] output,
            out size_t count) @nogc nothrow
    {
        count = 0;
        if (offset >= data.bytes)
            return Result.ok;
        size_t wanted = output.length;
        if (wanted > data.bytes - offset)
            wanted = cast(size_t)(data.bytes - offset);
        size_t at;
        long lcn;
        ulong first;
        while (count < wanted && at < data.runBytes && data.runs[at])
        {
            ulong clusters, physical;
            bool sparse;
            auto status = run(data.runs[0 .. data.runBytes], at, lcn, clusters, physical, sparse);
            if (status != Result.ok || clusters > ulong.max / clusterBytes)
                return Result.invalid;
            ulong bytes = clusters * clusterBytes;
            if (offset >= first && offset - first < bytes)
            {
                size_t take = wanted - count;
                if (take > bytes - (offset - first))
                    take = cast(size_t)(bytes - (offset - first));
                if (sparse || offset >= data.initialized)
                    output[count .. count + take] = 0;
                else
                {
                    if (take > data.initialized - offset)
                        take = cast(size_t)(data.initialized - offset);
                    status = volume.read(physical * clusterBytes + offset - first,
                            output[count .. count + take]);
                    if (status != Result.ok)
                        return status;
                }
                offset += take;
                count += take;
                // Revisit this run if we just reached initialized_size inside it.
                if (count < wanted && offset - first < bytes)
                {
                    size_t zeros = wanted - count;
                    if (zeros > bytes - (offset - first))
                        zeros = cast(size_t)(bytes - (offset - first));
                    output[count .. count + zeros] = 0;
                    count += zeros;
                    offset += zeros;
                }
            }
            if (bytes > ulong.max - first)
                return Result.invalid;
            first += bytes;
        }
        return count == wanted ? Result.ok : Result.invalid;
    }

    private Result readRecord(ulong number, ubyte[] output) @nogc nothrow
    {
        if (number >= mft.bytes / recordBytes)
            return Result.invalid;
        size_t count;
        auto result = readStream(mft, number * recordBytes, output[0 .. recordBytes], count);
        if (result != Result.ok || count != recordBytes)
            return result == Result.ok ? Result.invalid : result;
        return fixup(output[0 .. recordBytes]);
    }

    private Result child(ulong parent, const(char)[] name, out ulong number) @nogc nothrow
    {
        number = 0;
        ubyte[4096] buffer;
        foreach (candidate; 16UL .. mft.bytes / recordBytes)
        {
            // Unallocated records may contain zeroes rather than FILE headers.
            size_t count;
            auto result = readStream(mft, candidate * recordBytes, buffer[0 .. recordBytes], count);
            if (result != Result.ok)
                return result;
            if (buffer[0 .. 4] != cast(const(ubyte)[]) "FILE" || !(le16(buffer[], 22) & 1))
                continue;
            result = fixup(buffer[0 .. recordBytes]);
            if (result != Result.ok)
                return result;
            uint used = le32(buffer[], 24);
            for (size_t at = le16(buffer[], 20); at < used; )
            {
                if (used - at < 4)
                    return Result.invalid;
                uint type = le32(buffer[], at);
                if (type == uint.max)
                    break;
                if (used - at < 24)
                    return Result.invalid;
                uint bytes = le32(buffer[], at + 4);
                if (bytes < 24 || (bytes & 7) || bytes > used - at)
                    return Result.invalid;
                if (type == 0x30)
                {
                    const(ubyte)[] value;
                    result = resident(buffer[at .. at + bytes], value);
                    if (result != Result.ok || value.length < 66 || value[64] * 2U > value.length - 66)
                        return Result.invalid;
                    bool match = le64(value, 0) == parent && value[64] == name.length;
                    foreach (index; 0 .. name.length)
                        if (index >= value[64] || le16(value, 66 + index * 2) != cast(ubyte) name[index])
                        {
                            match = false;
                            break;
                        }
                    if (match)
                    {
                        number = candidate | cast(ulong) le16(buffer[], 16) << 48;
                        return Result.ok;
                    }
                }
                at += bytes;
            }
        }
        return Result.notFound;
    }

    Result read(const(char)[] path, ulong offset, ubyte[] output, out size_t count, ulong* fileBytes = null) @nogc nothrow
    {
        count = 0;
        if (!mounted || !validDiskPath(path))
            return Result.invalid;
        foreach (character; path)
            if (cast(ubyte) character > 127)
                return Result.unsupported;
        ubyte[4096] buffer;
        auto result = readRecord(5, buffer[]);
        if (result != Result.ok)
            return result;
        ulong current = 5 | cast(ulong) le16(buffer[], 16) << 48;
        size_t start = 1;
        foreach (at; 1 .. path.length + 1)
            if (at == path.length || path[at] == '/')
            {
                if ((le16(buffer[], 22) & 3) != 3)
                    return Result.notFound;
                result = child(current, path[start .. at], current);
                if (result != Result.ok)
                    return result;
                result = readRecord(current & 0xffffffffffffUL, buffer[]);
                if (result != Result.ok)
                    return result;
                start = at + 1;
            }
        if ((le16(buffer[], 22) & 3) != 1)
            return Result.invalid;
        const(ubyte)[] attribute;
        result = findAttribute(buffer[0 .. recordBytes], 0x80, attribute);
        if (result != Result.ok)
            return result;
        if (attribute[8] == 0)
        {
            const(ubyte)[] value;
            result = resident(attribute, value);
            if (result != Result.ok)
                return result;
            if (fileBytes !is null)
                *fileBytes = value.length;
            if (offset >= value.length)
                return Result.ok;
            count = output.length < value.length - offset ? output.length : cast(size_t)(value.length - offset);
            foreach (index; 0 .. count)
                output[index] = value[cast(size_t) offset + index];
            return Result.ok;
        }
        Stream data;
        result = stream(attribute, data);
        if (result != Result.ok)
            return result;
        if (fileBytes !is null)
            *fileBytes = data.bytes;
        return readStream(data, offset, output, count);
    }
}
