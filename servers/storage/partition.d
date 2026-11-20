module servers.storage.partition;

import abi.native : Result;
import drivers.block.device : BlockDevice;
import servers.vfs.volume : le16, le32, le64;

/**
 * Bounded MBR/GPT partition discovery.
 *
 * This is discovery only: it validates table geometry and reports partition
 * ranges. Filesystem format detection remains in servers/vfs/disk.d, and a
 * caller passes the selected first sector and sector count to DiskFilesystem.
 * GPT entry checksums and backup-table validation are not implemented.
 */
enum PartitionScheme : ubyte
{
    none,
    mbr,
    gpt
}

struct Partition
{
    ulong first;
    ulong sectors;
    ubyte type;
    ubyte index;
}

struct PartitionTable
{
    Partition[32] partitions;
    PartitionScheme scheme;
    uint count;

    Result discover(BlockDevice device) @nogc nothrow
    {
        this = PartitionTable.init;
        if (device.sectors == 0)
            return Result.invalid;

        ubyte[512] boot;
        auto result = device.read(0, boot[]);
        if (result != Result.ok)
            return result;

        ubyte[512] header;
        result = device.read(1, header[]);
        if (result == Result.ok && header[0 .. 8] == cast(const(ubyte)[]) "EFI PART")
        {
            scheme = PartitionScheme.gpt;
            return gpt(device, header[]);
        }
        if (result != Result.ok && result != Result.invalid)
            return result;

        if (boot[510] != 0x55 || boot[511] != 0xaa)
            return Result.unsupported;
        scheme = PartitionScheme.mbr;
        return mbr(device, boot[]);
    }

    private Result mbr(BlockDevice device, const(ubyte)[] boot) @nogc nothrow
    {
        for (uint i; i < 4; ++i)
        {
            size_t at = 446 + i * 16;
            ubyte type = boot[at + 4];
            ulong first = le32(boot, at + 8);
            ulong sectors = le32(boot, at + 12);
            if (!type || !sectors)
                continue;
            if (first >= device.sectors || sectors > device.sectors - first)
                return Result.invalid;
            if (overlaps(first, sectors))
                return Result.invalid;
            partitions[count++] = Partition(first, sectors, type, cast(ubyte) i);
        }
        return count ? Result.ok : Result.notFound;
    }

    private Result gpt(BlockDevice device, const(ubyte)[] header) @nogc nothrow
    {
        if (le32(header, 12) < 92 || le32(header, 12) > header.length)
            return Result.unsupported;
        ulong entriesLba = le64(header, 72);
        uint entriesCount = le32(header, 80);
        uint entrySize = le32(header, 84);
        if (entriesLba == 0 || entriesLba >= device.sectors || entriesCount == 0
                || entriesCount > partitions.length)
            return Result.invalid;
        if (entrySize < 128 || entrySize > 512 || entrySize % 128 != 0)
            return Result.unsupported;

        ubyte[512] entryBytes;
        for (uint i; i < entriesCount; ++i)
        {
            ulong offset = entriesLba * 512 + cast(ulong) i * entrySize;
            if (offset > ulong.max - 512)
                return Result.invalid;
            ulong sector = offset / 512;
            size_t within = cast(size_t)(offset % 512);
            if (sector >= device.sectors || within + entrySize > entryBytes.length)
                return Result.invalid;
            auto result = device.read(sector, entryBytes[]);
            if (result != Result.ok)
                return result;
            auto entry = entryBytes[within .. within + entrySize];
            bool used;
            foreach (j; 0 .. 16)
                if (entry[j])
                    used = true;
            if (!used)
                continue;
            ulong first = le64(entry, 32);
            ulong last = le64(entry, 40);
            if (first > last || first >= device.sectors)
                return Result.invalid;
            ulong sectors = last - first + 1;
            if (sectors > device.sectors - first || overlaps(first, sectors))
                return Result.invalid;
            partitions[count++] = Partition(first, sectors, 0, cast(ubyte) i);
        }
        return count ? Result.ok : Result.notFound;
    }

    private bool overlaps(ulong first, ulong sectors) const @nogc nothrow
    {
        foreach (partition; partitions[0 .. count])
            if (first < partition.first + partition.sectors
                    && partition.first < first + sectors)
                return true;
        return false;
    }
}
