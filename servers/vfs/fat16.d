module servers.vfs.fat16;

import abi.native;
import drivers.block.device;
import servers.vfs.fat_write;
import servers.vfs.volume : Volume;

/**
 * FAT16 volume with 512-byte sectors and root-directory 8.3 names.
 *
 * The caller owns the underlying BlockDevice and serializes access. No pointers
 * into device buffers escape this module. A failed mount leaves the volume
 * unusable; file-chain validation happens before any bytes reach the caller.
 * Long names, subdirectories and FAT updates are deliberately unsupported.
 */
struct Fat16
{
    private BlockDevice disk;
    private ulong volumeStart;
    private uint totalSectors;
    private uint fatStart;
    private uint rootStart;
    private uint dataStart;
    private uint clusters;
    private ushort rootEntries;
    private ubyte sectorsPerCluster;
    private bool mounted;
    private FatOverwrite writer;

    private static ushort le16(const(ubyte)[] bytes, size_t offset) @nogc nothrow
    {
        return cast(ushort)(bytes[offset] | cast(uint) bytes[offset + 1] << 8);
    }

    private static uint le32(const(ubyte)[] bytes, size_t offset) @nogc nothrow
    {
        return le16(bytes, offset) | cast(uint) le16(bytes, offset + 2) << 16;
    }

    /// Start is a sector offset, allowing a partition manager to select a volume.
    Result mount(BlockDevice device, ulong start = 0, bool overwrite = false) @nogc nothrow
    {
        this = Fat16.init;
        if (start >= device.sectors)
            return Result.invalid;
        ubyte[512] boot;
        auto result = device.read(start, boot[]);
        if (result != Result.ok)
            return result;
        if (boot[510] != 0x55 || boot[511] != 0xaa || le16(boot[], 11) != 512)
            return Result.invalid;

        uint reserved = le16(boot[], 14);
        uint fats = boot[16];
        uint fatSectors = le16(boot[], 22);
        uint entries = le16(boot[], 17);
        uint clusterSectors = boot[13];
        uint total = le16(boot[], 19);
        if (total == 0)
            total = le32(boot[], 32);
        if (reserved == 0 || fats == 0 || fats > 2 || fatSectors == 0 || entries == 0
                || clusterSectors == 0 || clusterSectors > 128
                || (clusterSectors & (clusterSectors - 1)) != 0)
            return Result.invalid;

        uint root = reserved + fats * fatSectors;
        uint data = root + (entries * 32 + 511) / 512;
        if (total <= data || total > device.sectors - start)
            return Result.invalid;
        uint clusterCount = (total - data) / clusterSectors;
        // FAT type is determined by data-cluster count, never by the OEM label.
        // Reserved FAT16 cluster IDs start at 0xfff0; don't accept them as data.
        if (clusterCount < 4085 || clusterCount > 0xffee
                || (clusterCount + 2) * 2 > fatSectors * 512)
            return Result.unsupported;
        disk = device;
        volumeStart = start;
        totalSectors = total;
        fatStart = reserved;
        rootStart = root;
        dataStart = data;
        clusters = clusterCount;
        rootEntries = cast(ushort) entries;
        sectorsPerCluster = cast(ubyte) clusterSectors;
        if (overwrite)
        {
            writer = FatOverwrite(Volume(device, start, total), reserved, fatSectors, fats, data,
                    clusters, clusterSectors, 0, root, entries);
            result = writer.writable();
            if (result != Result.ok)
                return result;
        }
        mounted = true;
        return Result.ok;
    }

    /// First sector outside this filesystem, relative to the underlying disk.
    ulong endSector() const @nogc nothrow
    {
        return volumeStart + totalSectors;
    }

    private Result sector(uint relative, ubyte[] output) @nogc nothrow
    {
        if (!mounted || relative >= totalSectors)
            return Result.invalid;
        return disk.read(volumeStart + relative, output);
    }

    private bool validCluster(uint cluster) const @nogc nothrow
    {
        return cluster >= 2 && cluster < clusters + 2 && cluster < 0xfff0;
    }

    private Result nextCluster(uint current, out uint next) @nogc nothrow
    {
        next = 0;
        if (!validCluster(current))
            return Result.invalid;
        ubyte[512] buffer;
        auto result = sector(fatStart + current / 256, buffer[]);
        if (result == Result.ok)
            next = le16(buffer[], (current % 256) * 2);
        return result;
    }

    private static Result shortName(const(char)[] name, out ubyte[11] key) @nogc nothrow
    {
        key[] = ' ';
        uint index, extension;
        bool dot;
        if (name.length == 0 || name.length > 12)
            return Result.invalid;
        foreach (character; name)
        {
            if (character == '.')
            {
                if (dot || index == 0)
                    return Result.invalid;
                dot = true;
                continue;
            }
            char upper = character >= 'a' && character <= 'z' ? cast(char)(character - 32) : character;
            // Keep the bootstrap interface unambiguous and reject traversal.
            if (!((upper >= 'A' && upper <= 'Z') || (upper >= '0' && upper <= '9') || upper == '_'))
                return Result.invalid;
            if (dot)
            {
                if (extension == 3)
                    return Result.invalid;
                key[8 + extension++] = upper;
            }
            else
            {
                if (index == 8)
                    return Result.invalid;
                key[index++] = upper;
            }
        }
        return dot && extension == 0 ? Result.invalid : Result.ok;
    }

    private Result lookup(const(char)[] name, out FatFile file) @nogc nothrow
    {
        if (!mounted)
            return Result.invalid;
        ubyte[11] key;
        auto result = shortName(name, key);
        if (result != Result.ok)
            return result;
        ubyte[512] buffer;
        foreach (entry; 0 .. cast(uint) rootEntries)
        {
            if (entry % 16 == 0)
            {
                result = sector(rootStart + entry / 16, buffer[]);
                if (result != Result.ok)
                    return result;
            }
            uint offset = entry % 16 * 32;
            if (buffer[offset] == 0)
                return Result.notFound;
            ubyte attributes = buffer[offset + 11];
            if (buffer[offset] == 0xe5 || (attributes & 0x18) != 0 || attributes == 0x0f)
                continue; // Deleted entries, directories, volume labels and LFN.
            if (buffer[offset .. offset + 11] != key[])
                continue;
            if (le16(buffer[], offset + 20) != 0)
                return Result.invalid; // FAT16 has no high cluster word.
            file = FatFile(le16(buffer[], offset + 26), le32(buffer[], offset + 28), attributes,
                    cast(ulong)(rootStart + entry / 16) * 512 + offset);
            return Result.ok;
        }
        return Result.notFound;
    }

    private Result validateChain(uint first, uint length) @nogc nothrow
    {
        if (length == 0)
            return first == 0 ? Result.ok : Result.invalid;
        uint clusterBytes = sectorsPerCluster * 512U;
        ulong required = (cast(ulong) length + clusterBytes - 1) / clusterBytes;
        if (required > clusters)
            return Result.invalid;
        uint current = first;
        foreach (index; 0 .. required)
        {
            uint next;
            auto result = nextCluster(current, next);
            if (result != Result.ok)
                return result;
            if (index + 1 == required)
                return next >= 0xfff8 ? Result.ok : Result.invalid;
            if (!validCluster(next))
                return Result.invalid;
            current = next;
        }
        return Result.invalid;
    }

    /// Read at most output.length bytes. EOF is ok with count zero.
    /// A media IO error can leave a counted prefix; metadata errors leave count zero.
    Result read(const(char)[] name, ulong offset, ubyte[] output, out size_t count, ulong* fileBytes = null) @nogc nothrow
    {
        count = 0;
        FatFile file;
        auto result = lookup(name, file);
        if (result != Result.ok)
            return result;
        auto length = file.length;
        result = validateChain(file.first, length);
        if (result != Result.ok)
            return result;
        if (fileBytes !is null)
            *fileBytes = length;
        if (offset >= length || output.length == 0)
            return Result.ok;
        uint clusterBytes = sectorsPerCluster * 512U;
        uint current = file.first;
        foreach (skip; 0 .. offset / clusterBytes)
        {
            uint next;
            result = nextCluster(current, next);
            if (result != Result.ok)
                return result;
            current = next;
        }
        size_t remaining = cast(size_t)(length - offset);
        if (remaining > output.length)
            remaining = output.length;
        uint within = cast(uint)(offset % clusterBytes);
        ubyte[512] buffer;
        while (count < remaining)
        {
            uint relative = dataStart + (current - 2) * sectorsPerCluster + within / 512;
            result = sector(relative, buffer[]);
            if (result != Result.ok)
                return result;
            size_t bytes = 512 - within % 512;
            if (bytes > remaining - count)
                bytes = remaining - count;
            output[count .. count + bytes] = buffer[within % 512 .. within % 512 + bytes];
            count += bytes;
            within += bytes;
            if (within == clusterBytes && count < remaining)
            {
                uint next;
                result = nextCluster(current, next);
                if (result != Result.ok)
                    return result;
                current = next;
                within = 0;
            }
        }
        return Result.ok;
    }

    Result write(scope const(char)[] name, ulong offset, scope const(ubyte)[] input,
            out size_t count) @nogc nothrow
    {
        count = 0;
        if (!mounted || !writer.copies)
            return Result.unsupported;
        FatFile file;
        auto result = lookup(name, file);
        if (result == Result.ok)
            result = validateChain(file.first, file.length);
        return result == Result.ok ? writer.write(file, offset, input, count) : result;
    }
}
