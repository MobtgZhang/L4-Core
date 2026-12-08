module servers.vfs.ext;

import abi.native : Result;
import drivers.block.device : BlockDevice;
import servers.vfs.volume;

/** Read-only EXT2/3/4 reader. Supports direct/indirect blocks, extent trees,
 * sparse files and nested directories, without GC or firmware dependencies.
 * Dirty journals are rejected: reading without replay could expose stale data.
 * Writes and journal replay must be implemented together before enabling RW.
 */
struct ExtFilesystem
{
    private Volume volume;
    private uint blockBytes, blocksPerGroup, inodesPerGroup, inodeCount;
    private uint inodeBytes, descriptorBytes, firstDataBlock;
    private ulong blockCount, groupCount;
    private bool mounted;
    private bool metadataChecksums;
    private uint checksumSeed;
    bool extents;
    bool journal;

    Result mount(BlockDevice device, ulong start = 0, ulong sectors = 0) @nogc nothrow
    {
        this = ExtFilesystem.init;
        auto result = volume.attach(device, start, sectors);
        if (result != Result.ok)
            return result;
        ubyte[1024] superblock;
        result = volume.read(1024, superblock[]);
        if (result != Result.ok)
            return result;
        auto s = superblock[];
        if (le16(s, 56) != 0xef53 || le32(s, 24) > 2 || le32(s, 76) > 1)
            return Result.invalid;
        uint incompatible = le32(s, 96), readOnly = le32(s, 100);
        // Recovery, compression, bigalloc, encryption, inline data and unknown
        // layouts are refused, even though the mount itself would be read-only.
        if ((incompatible & ~0x22c2U) != 0 || (readOnly & ~0x247bU) != 0)
            return Result.unsupported;
        if ((le16(s, 58) & 1) == 0 || (le16(s, 58) & 2) != 0)
            return Result.busy;
        if (readOnly & 0x400)
        {
            if (s[373] != 1 || crc32c(0xffffffff, s[0 .. 1020]) != le32(s, 1020))
                return Result.invalid;
            metadataChecksums = true;
            checksumSeed = incompatible & 0x2000 ? le32(s, 624) : crc32c(0xffffffff, s[104 .. 120]);
        }
        blockBytes = 1024U << le32(s, 24);
        blockCount = le32(s, 4);
        if (incompatible & 0x80)
            blockCount |= cast(ulong) le32(s, 336) << 32;
        firstDataBlock = le32(s, 20);
        blocksPerGroup = le32(s, 32);
        inodesPerGroup = le32(s, 40);
        inodeCount = le32(s, 0);
        inodeBytes = le32(s, 76) == 0 ? 128 : le16(s, 88);
        descriptorBytes = incompatible & 0x80 ? le16(s, 254) : 32;
        if (blockCount <= firstDataBlock || blockCount > volume.sectors / (blockBytes / 512)
                || firstDataBlock != (blockBytes == 1024 ? 1 : 0)
                || blocksPerGroup == 0 || blocksPerGroup > blockBytes * 8
                || inodesPerGroup == 0 || inodesPerGroup > blockBytes * 8 || inodeCount < 2
                || inodeBytes < 128 || inodeBytes > blockBytes || (inodeBytes & (inodeBytes - 1))
                || descriptorBytes != (incompatible & 0x80 ? 64 : 32))
            return Result.invalid;
        groupCount = (blockCount - firstDataBlock + blocksPerGroup - 1) / blocksPerGroup;
        if ((cast(ulong) inodeCount + inodesPerGroup - 1) / inodesPerGroup > groupCount
                || groupCount * descriptorBytes > (blockCount - firstDataBlock - 1) * blockBytes)
            return Result.invalid;
        extents = (incompatible & 0x40) != 0;
        journal = (le32(s, 92) & 4) != 0;
        mounted = true;
        return Result.ok;
    }

    ulong endSector() const @nogc nothrow
    {
        return volume.start + blockCount * (blockBytes / 512);
    }

    private static uint crc32c(uint crc, const(ubyte)[] bytes) @nogc nothrow
    {
        foreach (value; bytes)
        {
            crc ^= value;
            foreach (_; 0 .. 8)
                crc = (crc >> 1) ^ ((crc & 1) ? 0x82f63b78U : 0);
        }
        return crc;
    }

    private Result block(ulong number, ubyte[] output) @nogc nothrow
    {
        if (number == 0 || number >= blockCount || output.length != blockBytes)
            return Result.invalid;
        return volume.read(number * blockBytes, output);
    }

    // Only the fixed inode prefix is needed. Extended inode fields remain on disk.
    private Result inode(uint number, out ubyte[128] data) @nogc nothrow
    {
        data[] = 0;
        if (!mounted || number == 0 || number > inodeCount)
            return Result.invalid;
        uint group = (number - 1) / inodesPerGroup;
        ubyte[64] descriptor;
        auto result = volume.read(cast(ulong)(firstDataBlock + 1) * blockBytes
                + cast(ulong) group * descriptorBytes, descriptor[0 .. descriptorBytes]);
        if (result != Result.ok)
            return result;
        ulong table = le32(descriptor[], 8);
        if (descriptorBytes == 64)
            table |= cast(ulong) le32(descriptor[], 40) << 32;
        ulong offset = cast(ulong)((number - 1) % inodesPerGroup) * inodeBytes;
        if (table == 0 || table >= blockCount || offset + inodeBytes > (blockCount - table) * blockBytes)
            return Result.invalid;
        ubyte[4096] full;
        result = volume.read(table * blockBytes + offset, full[0 .. inodeBytes]);
        if (result != Result.ok)
            return result;
        if (metadataChecksums)
        {
            uint expected = le16(full[], 124);
            full[124] = full[125] = 0;
            bool high = inodeBytes > 128 && le16(full[], 128) >= 4;
            if (high)
            {
                if (le16(full[], 128) > inodeBytes - 128)
                    return Result.invalid;
                expected |= cast(uint) le16(full[], 130) << 16;
                full[130] = full[131] = 0;
            }
            ubyte[4] encoded;
            foreach (index; 0 .. 4)
                encoded[index] = cast(ubyte)(number >> (index * 8));
            uint crc = crc32c(checksumSeed, encoded[]);
            crc = crc32c(crc, full[100 .. 104]); // inode generation
            crc = crc32c(crc, full[0 .. inodeBytes]);
            if ((high ? crc : crc & 0xffff) != expected)
                return Result.invalid;
        }
        foreach (index; 0 .. data.length)
            data[index] = full[index];
        if (result == Result.ok && (le32(data[], 32) & (0x4U | 0x800U | 0x100000U | 0x10000000U)))
            return Result.unsupported;
        return result;
    }

    private static ulong length(const(ubyte)[] node) @nogc nothrow
    {
        return le32(node, 4) | cast(ulong) le32(node, 108) << 32;
    }

    private Result extentBlock(const(ubyte)[] root, uint logical, out ulong physical) @nogc nothrow
    {
        physical = 0;
        ubyte[4096] buffer;
        auto tree = root;
        uint expected = le16(root, 6);
        if (expected > 5)
            return Result.invalid;
        while (true)
        {
            uint entries = le16(tree, 2), capacity = le16(tree, 4), depth = le16(tree, 6);
            if (le16(tree, 0) != 0xf30a || depth != expected || entries > capacity
                    || capacity > (tree.length - 12) / 12 || capacity == 0)
                return Result.invalid;
            size_t chosen = size_t.max;
            uint previous;
            foreach (index; 0 .. entries)
            {
                size_t at = 12 + index * 12;
                uint first = le32(tree, at);
                if (index && first <= previous)
                    return Result.invalid;
                previous = first;
                if (first <= logical)
                    chosen = at;
            }
            if (chosen == size_t.max)
                return Result.ok; // A hole preceding the first extent.
            if (depth == 0)
            {
                uint count = le16(tree, chosen + 4);
                bool unwritten = count > 32768;
                if (unwritten)
                    count -= 32768;
                ulong start = le32(tree, chosen + 8) | cast(ulong) le16(tree, chosen + 6) << 32;
                uint displacement = logical - le32(tree, chosen);
                if (count == 0 || start == 0 || start >= blockCount || count > blockCount - start)
                    return Result.invalid;
                if (displacement < count && !unwritten)
                    physical = start + displacement;
                return Result.ok;
            }
            ulong child = le32(tree, chosen + 4) | cast(ulong) le16(tree, chosen + 8) << 32;
            auto result = block(child, buffer[0 .. blockBytes]);
            if (result != Result.ok)
                return result;
            tree = buffer[0 .. blockBytes];
            --expected; // Strictly decreasing depth also prevents pointer cycles.
        }
    }

    private Result dataBlock(const(ubyte)[] node, ulong logical, out ulong physical) @nogc nothrow
    {
        physical = 0;
        if (logical > uint.max)
            return Result.unsupported;
        if (le32(node, 32) & 0x80000)
            return extents ? extentBlock(node[40 .. 100], cast(uint) logical, physical) : Result.invalid;
        if (logical < 12)
            physical = le32(node, 40 + cast(size_t) logical * 4);
        else
        {
            logical -= 12;
            ulong fanout = blockBytes / 4, span = fanout;
            uint depth = 1;
            while (logical >= span && depth < 3)
            {
                logical -= span;
                span *= fanout;
                ++depth;
            }
            if (logical >= span)
                return Result.invalid;
            physical = le32(node, 40 + (11 + depth) * 4);
            ubyte[4] pointer;
            while (depth-- && physical != 0)
            {
                if (physical >= blockCount)
                    return Result.invalid;
                span /= fanout;
                auto result = volume.read(physical * blockBytes + logical / span * 4, pointer[]);
                if (result != Result.ok)
                    return result;
                physical = le32(pointer[], 0);
                logical %= span;
            }
        }
        return physical < blockCount ? Result.ok : Result.invalid;
    }

    private Result child(const(ubyte)[] directory, const(char)[] name, out uint number) @nogc nothrow
    {
        number = 0;
        ulong bytes = length(directory);
        if ((le16(directory, 0) & 0xf000) != 0x4000)
            return Result.notFound;
        if (bytes % blockBytes || bytes / blockBytes > 65536)
            return Result.unsupported;
        ubyte[4096] buffer;
        for (ulong logical; logical < bytes / blockBytes; ++logical)
        {
            ulong physical;
            auto result = dataBlock(directory, logical, physical);
            if (result != Result.ok || physical == 0)
                return result == Result.ok ? Result.invalid : result;
            result = block(physical, buffer[0 .. blockBytes]);
            if (result != Result.ok)
                return result;
            for (size_t at; at < blockBytes; )
            {
                if (blockBytes - at < 8)
                    return Result.invalid;
                uint entry = le32(buffer[], at), record = le16(buffer[], at + 4);
                uint nameBytes = buffer[at + 6];
                if (record < 8 || (record & 3) || record > blockBytes - at || nameBytes > record - 8)
                    return Result.invalid;
                if (entry && nameBytes == name.length
                        && buffer[at + 8 .. at + 8 + nameBytes] == cast(const(ubyte)[]) name)
                {
                    number = entry;
                    return number <= inodeCount ? Result.ok : Result.invalid;
                }
                at += record;
            }
        }
        return Result.notFound;
    }

    Result read(const(char)[] path, ulong offset, ubyte[] output, out size_t count, ulong* fileBytes = null) @nogc nothrow
    {
        count = 0;
        if (!mounted || !validDiskPath(path))
            return Result.invalid;
        ubyte[128] node;
        auto result = inode(2, node);
        size_t start = 1;
        foreach (at; 1 .. path.length + 1)
        {
            if (result != Result.ok)
                return result;
            if (at == path.length || path[at] == '/')
            {
                uint next;
                result = child(node[], path[start .. at], next);
                if (result != Result.ok)
                    return result;
                result = inode(next, node);
                start = at + 1;
            }
        }
        if (result != Result.ok)
            return result;
        if ((le16(node[], 0) & 0xf000) != 0x8000)
            return Result.unsupported; // Never silently follow a symlink.
        ulong bytes = length(node[]);
        if (fileBytes !is null)
            *fileBytes = bytes;
        if (offset >= bytes)
            return Result.ok;
        size_t wanted = output.length;
        if (wanted > bytes - offset)
            wanted = cast(size_t)(bytes - offset);
        while (count < wanted)
        {
            ulong physical;
            result = dataBlock(node[], offset / blockBytes, physical);
            if (result != Result.ok)
                return result;
            size_t within = cast(size_t)(offset % blockBytes);
            size_t take = blockBytes - within;
            if (take > wanted - count)
                take = wanted - count;
            if (physical == 0)
                output[count .. count + take] = 0;
            else
            {
                result = volume.read(physical * blockBytes + within, output[count .. count + take]);
                if (result != Result.ok)
                    return result;
            }
            count += take;
            offset += take;
        }
        return Result.ok;
    }
}
