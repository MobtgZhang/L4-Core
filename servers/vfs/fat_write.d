module servers.vfs.fat_write;

import abi.native : Result;
import servers.vfs.volume : Volume, le16, le32;

struct FatFile
{
    uint first, length;
    ubyte attributes;
    ulong directoryOffset;
}

struct FatOverwrite
{
    Volume volume;
    uint fatStart, fatSectors, copies, dataStart, clusters, sectorsPerCluster;
    uint rootCluster, rootStart, rootEntries;

    private struct Reference
    {
        uint cluster, predecessor;
    }

    private struct DirectoryCursor
    {
        uint cluster, entry;
    }

    private alias References = Reference[512];
    private enum overwriteClusterLimit = 1024 * 1024;

    Result writable() @nogc nothrow
    {
        if (!copies || clusters > overwriteClusterLimit
                || volume.disk.writeSector is null || volume.disk.flushSectors is null)
            return Result.unsupported;
        ubyte[512] buffer;
        uint cleanMask = rootCluster ? 0x0c000000 : 0xc000;
        foreach (copy; 0 .. copies)
        {
            auto result = readSector(fatStart + copy * fatSectors, buffer[]);
            if (result != Result.ok)
                return result;
            if ((fatEntry(buffer[], 1) & cleanMask) != cleanMask)
                return Result.denied;
        }
        return Result.ok;
    }

    private uint fatEntry(scope const(ubyte)[] buffer, uint index) const @nogc nothrow
    {
        return rootCluster ? le32(buffer, index * 4) & 0x0fffffff : le16(buffer, index * 2);
    }

    private bool validCluster(uint cluster) const @nogc nothrow
    {
        return cluster >= 2 && cluster < clusters + 2;
    }

    private uint clusterSector(uint cluster) const @nogc nothrow
    {
        return dataStart + (cluster - 2) * sectorsPerCluster;
    }

    private Result readSector(uint relative, ubyte[] buffer) @nogc nothrow
    {
        return volume.disk.read(volume.start + relative, buffer);
    }

    private Result next(uint cluster, out uint following) @nogc nothrow
    {
        if (!validCluster(cluster))
            return Result.invalid;
        ubyte[512] buffer;
        uint entries = rootCluster ? 128 : 256;
        auto result = readSector(fatStart + cluster / entries, buffer[]);
        if (result == Result.ok)
            following = fatEntry(buffer[], cluster % entries);
        return result;
    }

    private size_t slot(ref const References refs, uint cluster) @nogc nothrow
    {
        size_t index = cluster % refs.length;
        while (refs[index].cluster != 0 && refs[index].cluster != cluster)
            index = (index + 1) % refs.length;
        return index;
    }

    private Result auditFat(ref const References refs) @nogc nothrow
    {
        ubyte[512] primary, mirror;
        uint entries = rootCluster ? 128 : 256;
        uint end = clusters + 2;
        for (uint base = 0; base < end; base += entries)
        {
            uint sector = fatStart + base / entries;
            auto result = readSector(sector, primary[]);
            if (result != Result.ok)
                return result;
            if (copies == 2)
            {
                result = readSector(sector + fatSectors, mirror[]);
                if (result != Result.ok)
                    return result;
            }
            for (uint index = 0; index < entries && base + index < end; ++index)
            {
                uint target = fatEntry(primary[], index);
                if (copies == 2 && target != fatEntry(mirror[], index))
                    return Result.invalid;
                uint predecessor = base + index;
                if (predecessor < 2 || !validCluster(target))
                    continue;
                auto expected = refs[slot(refs, target)];
                if (expected.cluster && expected.predecessor != predecessor)
                    return Result.invalid;
            }
        }
        return Result.ok;
    }

    private Result auditDirectories(ref const References refs, FatFile file) @nogc nothrow
    {
        DirectoryCursor[32] stack;
        uint depth = 1, visited = 1;
        stack[0].cluster = rootCluster;
        if (rootCluster && refs[slot(refs, rootCluster)].cluster)
            return Result.invalid;

        bool found;
        ubyte[512] buffer;
        uint cached = uint.max;
        for (; depth;)
        {
            auto cursor = &stack[depth - 1];
            uint entries = cursor.cluster ? sectorsPerCluster * 16 : rootEntries;
            if (cursor.entry == entries)
            {
                if (cursor.cluster)
                {
                    uint following;
                    auto result = next(cursor.cluster, following);
                    if (result != Result.ok)
                        return result;
                    if (validCluster(following))
                    {
                        if (++visited > clusters || refs[slot(refs, following)].cluster)
                            return Result.invalid;
                        *cursor = DirectoryCursor(following, 0);
                        continue;
                    }
                    if (following < (rootCluster ? 0x0ffffff8 : 0xfff8))
                        return Result.invalid;
                }
                --depth;
                continue;
            }
            uint sector = (cursor.cluster ? clusterSector(cursor.cluster) : rootStart) + cursor.entry / 16;
            uint entry = cursor.entry++ % 16 * 32;
            if (cached != sector)
            {
                auto result = readSector(sector, buffer[]);
                if (result != Result.ok)
                    return result;
                cached = sector;
            }
            if (buffer[entry] == 0)
            {
                --depth;
                continue;
            }
            ubyte attributes = buffer[entry + 11];
            if (buffer[entry] == 0xe5 || attributes == 0x0f || (attributes & 0x18) == 8)
                continue;
            uint first = le16(buffer[], entry + 26);
            if (rootCluster)
                first |= (cast(uint) le16(buffer[], entry + 20) << 16) & 0x0fffffff;
            if (validCluster(first) && refs[slot(refs, first)].cluster)
            {
                ulong offset = cast(ulong) sector * 512 + entry;
                if (offset != file.directoryOffset || found || first != file.first || (attributes & 0x19))
                    return Result.invalid;
                found = true;
            }
            if (!(attributes & 16))
                continue;
            auto name = cast(const(char)[]) buffer[entry .. entry + 11];
            if (name == ".          " || name == "..         ")
                continue;
            if (!validCluster(first) || depth == stack.length || ++visited > clusters)
                return Result.invalid;
            stack[depth++] = DirectoryCursor(first, 0);
        }
        return found ? Result.ok : Result.invalid;
    }

    Result write(FatFile file, ulong offset, scope const(ubyte)[] input, out size_t count) @nogc nothrow
    {
        count = 0;
        auto result = writable();
        if (result != Result.ok)
            return result;
        if (file.attributes & 1)
            return Result.denied;
        if (offset > file.length || input.length > file.length - offset)
            return Result.invalid;
        if (!input.length)
            return Result.ok;

        References refs;
        uint clusterBytes = sectorsPerCluster * 512;
        ulong firstIndex = offset / clusterBytes;
        ulong lastIndex = (offset + input.length - 1) / clusterBytes;
        if (lastIndex >= refs.length / 2)
            return Result.unsupported;
        uint firstWrite, cluster = file.first, previous;
        foreach (index; 0 .. lastIndex + 1)
        {
            if (!validCluster(cluster))
                return Result.invalid;
            size_t indexInTable = slot(refs, cluster);
            if (refs[indexInTable].cluster)
                return Result.invalid;
            refs[indexInTable] = Reference(cluster, previous);
            if (index == firstIndex)
                firstWrite = cluster;
            if (index != lastIndex)
            {
                previous = cluster;
                result = next(previous, cluster);
                if (result != Result.ok)
                    return result;
            }
        }
        result = auditFat(refs);
        if (result == Result.ok)
            result = auditDirectories(refs, file);
        if (result != Result.ok)
            return result;

        cluster = firstWrite;
        uint within = cast(uint)(offset % clusterBytes);
        while (count < input.length)
        {
            size_t take = clusterBytes - within;
            if (take > input.length - count)
                take = input.length - count;
            size_t written;
            result = volume.overwrite(cast(ulong) clusterSector(cluster) * 512 + within,
                    input[count .. count + take], written);
            count += written;
            if (result != Result.ok || count == input.length)
                break;
            uint following;
            result = next(cluster, following);
            if (result != Result.ok)
                break;
            if (!validCluster(following) || refs[slot(refs, following)].predecessor != cluster)
            {
                result = Result.invalid;
                break;
            }
            cluster = following;
            within = 0;
        }
        if (!count)
            return result;
        result = volume.disk.flush();
        if (result != Result.ok)
            count = 0;
        return result;
    }
}
