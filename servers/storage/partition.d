module servers.storage.partition;

import abi.native : Result;
import drivers.block.device : BlockDevice;
import servers.vfs.volume : crc32, le16, le32, le64;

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
    uint index;
    ubyte[16] typeGuid;
}

enum ubyte[16] linuxFilesystemGuid = [0xaf, 0x3d, 0xc6, 0x0f, 0x83, 0x84,
    0x72, 0x47, 0x8e, 0x79, 0x3d, 0x69, 0xd8, 0x47, 0x7d, 0xe4];

enum ubyte[16] testScratchGuid = [0x48, 0x7f, 0xa0, 0x42, 0xde, 0x62,
    0xb7, 0x4c, 0x8f, 0xd3, 0x4f, 0xd2, 0xb8, 0xcb, 0x65, 0x0d];
enum testScratchMarker = "L4-CORE QEMU SCRATCH V1";
enum ubyte[16] testFatGuid = [0xa5, 0x6e, 0x21, 0x83, 0x7b, 0xdc,
    0xce, 0x45, 0xb8, 0x01, 0x60, 0xb5, 0xb1, 0xe2, 0xbc, 0x68];
enum ubyte[16] persistentDataGuid = [0xbc, 0x45, 0x3f, 0x26, 0x07, 0xde,
    0x37, 0x43, 0x85, 0x10, 0x9e, 0x6c, 0xb5, 0xcb, 0xad, 0xf3];

struct PartitionTable
{
    Partition[32] partitions;
    PartitionScheme scheme;
    uint count;

    private struct GptHeader
    {
        ulong firstUsable, lastUsable, arrayLba;
        uint entryCount, entrySize, arrayCrc;
        ubyte[16] diskGuid;
    }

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
        if (device.sectors > 1)
        {
            result = device.read(1, header[]);
            if (result != Result.ok)
                return result;
        }
        bool mbrSignature = boot[510] == 0x55 && boot[511] == 0xaa;
        bool protective;
        if (mbrSignature)
            foreach (index; 0 .. 4)
                protective |= boot[450 + index * 16] == 0xee;

        PartitionTable candidate;
        if (protective || gptSignature(header[]))
        {
            if (!protective || !validProtectiveMbr(boot[], device.sectors))
                return Result.invalid;
            candidate.scheme = PartitionScheme.gpt;
            result = candidate.gpt(device, header[]);
        }
        else if (mbrSignature)
        {
            candidate.scheme = PartitionScheme.mbr;
            result = candidate.mbr(device, boot[]);
        }
        else
            return Result.notFound;

        if (result == Result.ok || result == Result.notFound)
            this = candidate;
        return result;
    }

    private Result mbr(BlockDevice device, const(ubyte)[] boot) @nogc nothrow
    {
        for (uint i; i < 4; ++i)
        {
            size_t at = 446 + i * 16;
            ubyte type = boot[at + 4];
            ulong first = le32(boot, at + 8);
            ulong sectors = le32(boot, at + 12);
            if (!type && !sectors)
                continue;
            if (!type || !sectors || !first || first >= device.sectors
                    || sectors > device.sectors - first)
                return Result.invalid;
            if (overlaps(first, sectors))
                return Result.invalid;
            partitions[count++] = Partition(first, sectors, type, i);
        }
        return count ? Result.ok : Result.notFound;
    }

    private Result gpt(BlockDevice device, const(ubyte)[] header) @nogc nothrow
    {
        GptHeader primary, backup;
        ulong backupLba = device.sectors - 1;
        auto result = decodeHeader(header, 1, backupLba, primary);
        if (result != Result.ok)
            return result;
        ubyte[512] backupBytes;
        result = device.read(backupLba, backupBytes[]);
        if (result != Result.ok)
            return result;
        result = decodeHeader(backupBytes[], backupLba, 1, backup);
        if (result != Result.ok)
            return result;
        if (primary.firstUsable != backup.firstUsable || primary.lastUsable != backup.lastUsable
                || primary.entryCount != backup.entryCount || primary.entrySize != backup.entrySize
                || primary.arrayCrc != backup.arrayCrc || primary.diskGuid != backup.diskGuid)
            return Result.invalid;

        result = readArray(device, primary, true);
        if (result != Result.ok)
            return result;
        result = readArray(device, backup, false);
        if (result != Result.ok)
            return result;
        return count ? Result.ok : Result.notFound;
    }

    private static bool gptSignature(const(ubyte)[] header) @nogc nothrow
    {
        return header[0 .. 8] == cast(const(ubyte)[]) "EFI PART";
    }

    private static bool validProtectiveMbr(const(ubyte)[] boot, ulong sectors) @nogc nothrow
    {
        ulong size = sectors - 1;
        if (size > uint.max)
            size = uint.max;
        const ubyte[48] unusedEntries;
        return boot[446] == 0 && boot[450] == 0xee && le32(boot, 454) == 1
            && le32(boot, 458) == size && boot[462 .. 510] == unusedEntries[];
    }

    private static Result decodeHeader(const(ubyte)[] bytes, ulong location, ulong alternate,
            out GptHeader header) @nogc nothrow
    {
        uint size = le32(bytes, 12);
        if (!gptSignature(bytes) || size < 92 || size > bytes.length || le32(bytes, 20)
                || le64(bytes, 24) != location || le64(bytes, 32) != alternate)
            return Result.invalid;
        if (le32(bytes, 8) != 0x00010000)
            return Result.unsupported;
        const ubyte[4] zeroCrc;
        uint checksum = crc32(uint.max, bytes[0 .. 16]);
        checksum = crc32(checksum, zeroCrc[]);
        if (~crc32(checksum, bytes[20 .. size]) != le32(bytes, 16))
            return Result.invalid;

        header.firstUsable = le64(bytes, 40);
        header.lastUsable = le64(bytes, 48);
        header.diskGuid[] = bytes[56 .. 72];
        header.arrayLba = le64(bytes, 72);
        header.entryCount = le32(bytes, 80);
        header.entrySize = le32(bytes, 84);
        header.arrayCrc = le32(bytes, 88);
        if (header.entrySize != 128 && header.entrySize != 256 && header.entrySize != 512)
            return Result.unsupported;
        if (!header.entryCount || header.entryCount > 4096)
            return Result.unsupported;
        ulong arrayBytes = cast(ulong) header.entryCount * header.entrySize;
        if (arrayBytes < 16384 || header.firstUsable > header.lastUsable
                || header.diskGuid == (ubyte[16]).init)
            return Result.invalid;
        ulong arraySectors = (arrayBytes + 511) / 512;
        if (location == 1)
        {
            if (header.arrayLba < 2 || header.arrayLba >= header.firstUsable
                    || arraySectors > header.firstUsable - header.arrayLba
                    || header.lastUsable >= alternate)
                return Result.invalid;
        }
        else if (header.arrayLba <= header.lastUsable || header.arrayLba >= location
                || arraySectors > location - header.arrayLba)
            return Result.invalid;
        return Result.ok;
    }

    private Result readArray(BlockDevice device, ref const GptHeader header, bool record) @nogc nothrow
    {
        ubyte[512] entryBytes;
        const ubyte[16] emptyGuid;
        uint checksum = uint.max;
        uint perSector = 512 / header.entrySize;
        for (uint index = 0; index < header.entryCount;)
        {
            auto result = device.read(header.arrayLba + index / perSector, entryBytes[]);
            if (result != Result.ok)
                return result;
            uint entries = header.entryCount - index;
            if (entries > perSector)
                entries = perSector;
            checksum = crc32(checksum, entryBytes[0 .. entries * header.entrySize]);
            if (record)
                foreach (entryIndex; 0 .. entries)
                {
                    uint start = entryIndex * header.entrySize;
                    auto entry = entryBytes[start .. start + header.entrySize];
                    if (entry[0 .. 16] == emptyGuid[])
                        continue;
                    ulong first = le64(entry, 32), last = le64(entry, 40);
                    if (first < header.firstUsable || first > last || last > header.lastUsable
                            || entry[16 .. 32] == emptyGuid[])
                        return Result.invalid;
                    ulong sectors = last - first + 1;
                    if (overlaps(first, sectors))
                        return Result.invalid;
                    if (count == partitions.length)
                        return Result.exhausted;
                    Partition partition = Partition(first, sectors, 0, index + entryIndex);
                    partition.typeGuid[] = entry[0 .. 16];
                    partitions[count++] = partition;
                }
            index += entries;
        }
        return ~checksum == header.arrayCrc ? Result.ok : Result.invalid;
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
