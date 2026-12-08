module servers.vfs.persistent;

import abi.native : Result;
import drivers.block.device : BlockDevice;
import servers.vfs.volume : crc32, le32, le64, validDiskPath;

enum persistentMarker = "L4-CORE DATA V1";

struct PersistentFiles
{
    enum mountPath = "/data";
    enum fileLimit = 16;
    enum fileBytes = 2048;
    enum volumeSectors = 1 + fileLimit * 10;

    private enum recordMagic = "L4FILE01";
    private struct Record
    {
        ulong generation;
        uint length, pathBytes, checksum;
        char[128] path;
    }

    private Record[fileLimit] records;
    private BlockDevice device;
    private ulong first;
    private bool faulted;

    bool mounted() const @nogc nothrow
    {
        return device.sectors != 0;
    }

    static bool includes(scope const(char)[] path) @nogc nothrow
    {
        return path == mountPath || (path.length > mountPath.length
            && path[0 .. mountPath.length] == mountPath && path[mountPath.length] == '/');
    }

    private static bool validName(scope const(char)[] path) @nogc nothrow
    {
        if (!includes(path) || path.length <= mountPath.length + 1 || path.length >= 128 || !validDiskPath(path))
            return false;
        foreach (character; path[mountPath.length + 1 .. $])
            if (character == '/')
                return false;
        return true;
    }

    Result mount(BlockDevice disk, ulong start, ulong sectors) @nogc nothrow
    {
        if (mounted())
            return Result.busy;
        if (sectors < volumeSectors || start >= disk.sectors || sectors > disk.sectors - start)
            return Result.invalid;
        ubyte[512] marker;
        auto result = disk.read(start, marker[]);
        if (result != Result.ok)
            return result;
        if (cast(const(char)[]) marker[0 .. persistentMarker.length] != persistentMarker
                || marker[persistentMarker.length] != 0)
            return Result.invalid;
        if (disk.writeSector is null)
            return Result.unsupported;
        result = disk.flush();
        if (result != Result.ok)
            return result;
        device = disk;
        first = start;
        foreach (index, ref current; records)
        {
            bool recoverable;
            foreach (bank; 0 .. 2)
            {
                Record candidate;
                bool empty;
                result = decode(index, bank, candidate, empty);
                if (result == Result.ok)
                {
                    recoverable = true;
                    if (candidate.generation > current.generation)
                        current = candidate;
                }
                else if (result == Result.invalid)
                    recoverable |= empty;
                else
                    break;
            }
            if (!recoverable || (result != Result.ok && result != Result.invalid)
                    || (current.pathBytes && find(current.path[0 .. current.pathBytes]) != index))
            {
                this = PersistentFiles.init;
                return result == Result.ok ? Result.invalid : result;
            }
        }
        return Result.ok;
    }

    private ulong sector(size_t index, ulong bank) const @nogc nothrow
    {
        return first + 1 + index * 10 + bank * 5;
    }

    private static uint checksum(scope const(ubyte)[] bytes) @nogc nothrow
    {
        return ~crc32(uint.max, bytes);
    }

    private static void store(scope ubyte[] bytes, ulong value) @nogc nothrow
    {
        foreach (index, ref byte_; bytes)
            byte_ = cast(ubyte)(value >> (8 * index));
    }

    private Result payload(ulong headerSector, scope ubyte[] bytes) @nogc nothrow
    {
        foreach (offset; 0 .. bytes.length / 512)
        {
            auto result = device.read(headerSector + 1 + offset, bytes[offset * 512 .. (offset + 1) * 512]);
            if (result != Result.ok)
                return result;
        }
        return Result.ok;
    }

    private Result decode(size_t index, ulong bank, out Record record, out bool empty) @nogc nothrow
    {
        ubyte[512] header;
        ulong address = sector(index, bank);
        auto result = device.read(address, header[]);
        if (result != Result.ok)
            return result;
        empty = true;
        foreach (byte_; header)
            if (byte_)
            {
                empty = false;
                break;
            }
        if (empty || cast(const(char)[]) header[0 .. 8] != recordMagic
                || le32(header[], 508) != checksum(header[0 .. 508]))
            return Result.invalid;
        record.generation = le64(header[], 8);
        record.pathBytes = le32(header[], 16);
        record.length = le32(header[], 20);
        record.checksum = le32(header[], 24);
        if (!record.generation || (record.generation & 1) != bank || record.pathBytes >= 128
                || record.length > fileBytes || (!record.pathBytes && record.length))
            return Result.invalid;
        if (record.pathBytes)
        {
            auto path = cast(const(char)[]) header[28 .. 28 + record.pathBytes];
            if (!validName(path))
                return Result.invalid;
            record.path[0 .. record.pathBytes] = path;
        }
        ubyte[fileBytes] bytes;
        return load(index, record, bytes[]);
    }

    private Result load(size_t index, ref const Record record, scope ubyte[] bytes) @nogc nothrow
    {
        if (record.length)
        {
            size_t padded = (record.length + 511) & ~511U;
            auto result = payload(sector(index, record.generation & 1), bytes[0 .. padded]);
            if (result != Result.ok)
                return result;
        }
        return checksum(bytes[0 .. record.length]) == record.checksum ? Result.ok : Result.invalid;
    }

    private size_t find(scope const(char)[] path) const @nogc nothrow
    {
        foreach (index, ref record; records)
            if (record.pathBytes == path.length && record.path[0 .. record.pathBytes] == path)
                return index;
        return records.length;
    }

    private Result commit(size_t index, ref Record record, scope const(ubyte)[] bytes) @nogc nothrow
    {
        if (records[index].generation == ulong.max)
            return Result.exhausted;
        record.generation = records[index].generation + 1;
        record.checksum = checksum(bytes[0 .. record.length]);
        ulong address = sector(index, record.generation & 1);
        ubyte[512] header;
        header[0 .. 8] = cast(const(ubyte)[]) recordMagic;
        store(header[8 .. 16], record.generation);
        store(header[16 .. 20], record.pathBytes);
        store(header[20 .. 24], record.length);
        store(header[24 .. 28], record.checksum);
        header[28 .. 28 + record.pathBytes] = cast(const(ubyte)[]) record.path[0 .. record.pathBytes];
        store(header[508 .. $], checksum(header[0 .. 508]));
        size_t count = (record.length + 511) / 512;
        if (count)
        {
            foreach (offset; 0 .. count)
            {
                auto result = device.write(address + 1 + offset, bytes[offset * 512 .. (offset + 1) * 512]);
                if (result != Result.ok)
                    return result;
            }
            auto result = device.flush();
            if (result != Result.ok)
                return result;
        }
        auto result = device.write(address, header[]);
        if (result == Result.ok)
            result = device.flush();
        if (result != Result.ok)
        {
            faulted = true;
            return result;
        }
        records[index] = record;
        return Result.ok;
    }

    Result create(scope const(char)[] path) @nogc nothrow
    {
        if (faulted)
            return Result.io;
        if (!validName(path))
            return Result.invalid;
        if (find(path) != records.length)
            return Result.busy;
        foreach (index, ref current; records)
            if (!current.pathBytes && current.generation != ulong.max)
            {
                Record record;
                record.pathBytes = cast(uint) path.length;
                record.path[0 .. path.length] = path;
                return commit(index, record, null);
            }
        return Result.exhausted;
    }

    Result remove(scope const(char)[] path) @nogc nothrow
    {
        if (faulted)
            return Result.io;
        if (path == mountPath)
            return Result.busy;
        auto index = find(path);
        if (index == records.length)
            return Result.notFound;
        Record deleted;
        return commit(index, deleted, null);
    }

    Result read(scope const(char)[] path, ulong offset, scope ubyte[] output, out size_t size,
            ulong* logicalBytes = null) @nogc nothrow
    {
        if (faulted)
            return Result.io;
        if (path == mountPath)
            return Result.invalid;
        auto index = find(path);
        if (index == records.length)
            return Result.notFound;
        auto record = &records[index];
        if (logicalBytes !is null)
            *logicalBytes = record.length;
        if (offset >= record.length || !output.length)
            return Result.ok;
        ubyte[fileBytes] bytes;
        auto result = load(index, *record, bytes[]);
        if (result != Result.ok)
            return result;
        size = record.length - cast(size_t) offset;
        if (size > output.length)
            size = output.length;
        output[0 .. size] = bytes[cast(size_t) offset .. cast(size_t) offset + size];
        return Result.ok;
    }

    Result write(scope const(char)[] path, ulong offset, scope const(ubyte)[] input, out size_t size) @nogc nothrow
    {
        if (faulted)
            return Result.io;
        auto index = find(path);
        if (index == records.length)
            return Result.notFound;
        if (offset > fileBytes || input.length > fileBytes - offset)
            return Result.exhausted;
        if (!input.length)
            return Result.ok;
        auto record = records[index];
        ubyte[fileBytes] bytes;
        auto result = load(index, record, bytes[]);
        if (result != Result.ok)
            return result;
        bytes[record.length .. $] = 0;
        bytes[cast(size_t) offset .. cast(size_t) offset + input.length] = input;
        if (offset + input.length > record.length)
            record.length = cast(uint)(offset + input.length);
        result = commit(index, record, bytes[]);
        if (result == Result.ok)
            size = input.length;
        return result;
    }
}
