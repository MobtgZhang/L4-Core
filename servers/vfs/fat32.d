module servers.vfs.fat32;

import abi.native : Result;
import drivers.block.device : BlockDevice;
import servers.vfs.volume;

/** Read-only FAT32 with nested 8.3 paths. VFAT long names are not aliases in
 * this interface: callers may use the short name stored beside the LFN record.
 * Chain traversal is bounded by the volume's cluster count, including directories.
 */
struct Fat32
{
    private Volume volume;
    private uint total, fatStart, dataStart, clusters, root;
    private uint clusterBytes, sectorsPerCluster;
    private bool mounted;

    Result mount(BlockDevice device, ulong start = 0, ulong sectors = 0) @nogc nothrow
    {
        this = Fat32.init;
        auto result = volume.attach(device, start, sectors);
        if (result != Result.ok)
            return result;
        ubyte[512] boot;
        result = volume.read(0, boot[]);
        if (result != Result.ok)
            return result;
        uint reserved = le16(boot[], 14), fats = boot[16];
        ulong fatSectors = le32(boot[], 36);
        total = le32(boot[], 32);
        sectorsPerCluster = boot[13];
        if (boot[510] != 0x55 || boot[511] != 0xaa || le16(boot[], 11) != 512
                || reserved == 0 || fats == 0 || fats > 2 || fatSectors == 0
                || le16(boot[], 17) || le16(boot[], 19) || le16(boot[], 22)
                || le16(boot[], 42) || sectorsPerCluster == 0 || sectorsPerCluster > 128
                || (sectorsPerCluster & (sectorsPerCluster - 1)))
            return Result.invalid;
        ulong firstData = reserved + fats * fatSectors;
        if (total <= firstData || total > volume.sectors)
            return Result.invalid;
        dataStart = cast(uint) firstData;
        clusters = (total - dataStart) / sectorsPerCluster;
        if (clusters < 65525 || clusters > 0x0fffffee || (cast(ulong) clusters + 2) * 4 > fatSectors * 512)
            return Result.unsupported;
        ushort flags = le16(boot[], 40);
        uint active = flags & 0x80 ? flags & 15 : 0;
        if (active >= fats)
            return Result.invalid;
        fatStart = cast(uint)(reserved + active * fatSectors);
        clusterBytes = sectorsPerCluster * 512;
        root = le32(boot[], 44);
        if (!validCluster(root))
            return Result.invalid;
        mounted = true;
        return Result.ok;
    }

    ulong endSector() const @nogc nothrow
    {
        return volume.start + total;
    }

    private bool validCluster(uint number) const @nogc nothrow
    {
        return number >= 2 && number < clusters + 2 && number < 0x0ffffff0;
    }

    private Result next(uint number, out uint following) @nogc nothrow
    {
        following = 0;
        if (!validCluster(number))
            return Result.invalid;
        ubyte[4] entry;
        auto result = volume.read(cast(ulong) fatStart * 512 + cast(ulong) number * 4, entry[]);
        if (result == Result.ok)
            following = le32(entry[], 0) & 0x0fffffff;
        return result;
    }

    private ulong clusterOffset(uint number) const @nogc nothrow
    {
        return cast(ulong) dataStart * 512 + cast(ulong)(number - 2) * clusterBytes;
    }

    private static Result shortName(const(char)[] name, out ubyte[11] key) @nogc nothrow
    {
        key[] = ' ';
        uint base, extension;
        bool dot;
        foreach (character; name)
        {
            if (character == '.')
            {
                if (dot || base == 0)
                    return Result.invalid;
                dot = true;
                continue;
            }
            auto upper = character >= 'a' && character <= 'z' ? character - 32 : character;
            if (!((upper >= 'A' && upper <= 'Z') || (upper >= '0' && upper <= '9') || upper == '_'))
                return Result.unsupported;
            if (dot)
            {
                if (extension == 3)
                    return Result.unsupported;
                key[8 + extension++] = cast(ubyte) upper;
            }
            else
            {
                if (base == 8)
                    return Result.unsupported;
                key[base++] = cast(ubyte) upper;
            }
        }
        return base && (!dot || extension) ? Result.ok : Result.invalid;
    }

    private Result child(uint directory, const(char)[] name, out uint first,
            out uint bytes, out bool isDirectory) @nogc nothrow
    {
        first = bytes = 0;
        isDirectory = false;
        ubyte[11] key;
        auto result = shortName(name, key);
        if (result != Result.ok)
            return result;
        ubyte[512] buffer;
        foreach (_; 0 .. clusters)
        {
            if (!validCluster(directory))
                return Result.invalid;
            foreach (sector; 0 .. sectorsPerCluster)
            {
                result = volume.read(clusterOffset(directory) + sector * 512, buffer[]);
                if (result != Result.ok)
                    return result;
                for (size_t at; at < 512; at += 32)
                {
                    if (buffer[at] == 0)
                        return Result.notFound;
                    if (buffer[at] == 0xe5 || (buffer[at + 11] & 8))
                        continue;
                    if (buffer[at .. at + 11] != key[])
                        continue;
                    first = le16(buffer[], at + 26) | cast(uint) le16(buffer[], at + 20) << 16;
                    bytes = le32(buffer[], at + 28);
                    isDirectory = (buffer[at + 11] & 16) != 0;
                    return Result.ok;
                }
            }
            uint following;
            result = next(directory, following);
            if (result != Result.ok)
                return result;
            if (following >= 0x0ffffff8)
                return Result.notFound;
            directory = following;
        }
        return Result.invalid;
    }

    private Result validateChain(uint first, uint bytes) @nogc nothrow
    {
        if (bytes == 0)
            return first == 0 ? Result.ok : Result.invalid;
        ulong required = (cast(ulong) bytes + clusterBytes - 1) / clusterBytes;
        if (required > clusters)
            return Result.invalid;
        foreach (index; 0 .. required)
        {
            uint following;
            auto result = next(first, following);
            if (result != Result.ok)
                return result;
            if (index + 1 == required)
                return following >= 0x0ffffff8 ? Result.ok : Result.invalid;
            first = following;
        }
        return Result.invalid;
    }

    Result read(const(char)[] path, ulong offset, ubyte[] output, out size_t count) @nogc nothrow
    {
        count = 0;
        if (!mounted || !validDiskPath(path))
            return Result.invalid;
        uint first = root, bytes;
        bool directory = true;
        size_t start = 1;
        foreach (at; 1 .. path.length + 1)
            if (at == path.length || path[at] == '/')
            {
                if (!directory)
                    return Result.notFound;
                auto result = child(first, path[start .. at], first, bytes, directory);
                if (result != Result.ok)
                    return result;
                start = at + 1;
            }
        if (directory)
            return Result.invalid;
        auto result = validateChain(first, bytes);
        if (result != Result.ok || offset >= bytes)
            return result;
        foreach (_; 0 .. offset / clusterBytes)
        {
            uint following;
            result = next(first, following);
            if (result != Result.ok)
                return result;
            first = following;
        }
        size_t wanted = output.length < bytes - offset ? output.length : cast(size_t)(bytes - offset);
        uint within = cast(uint)(offset % clusterBytes);
        while (count < wanted)
        {
            size_t take = clusterBytes - within;
            if (take > wanted - count)
                take = wanted - count;
            result = volume.read(clusterOffset(first) + within, output[count .. count + take]);
            if (result != Result.ok)
                return result;
            count += take;
            within = 0;
            if (count < wanted)
            {
                uint following;
                result = next(first, following);
                if (result != Result.ok)
                    return result;
                first = following;
            }
        }
        return Result.ok;
    }
}
