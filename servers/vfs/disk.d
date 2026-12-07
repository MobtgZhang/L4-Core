module servers.vfs.disk;

import abi.native : Result;
import drivers.block.device : BlockDevice;
import servers.vfs.volume;
import servers.vfs.ext;
import servers.vfs.fat16;
import servers.vfs.fat32;
import servers.vfs.ntfs;

enum FilesystemKind : ubyte { none, fat16, fat32, ntfs, ext2, ext3, ext4 }

/// Device-independent filesystem dispatch. Partition selection is explicit;
/// mount never scans arbitrary sectors or guesses a filesystem after corruption.
struct DiskFilesystem
{
    private FilesystemKind kind_;
    private Fat16 fat16;
    private Fat32 fat32;
    private Ntfs ntfs;
    private ExtFilesystem ext;

    FilesystemKind kind() const @nogc nothrow { return kind_; }

    Result mount(BlockDevice device, ulong first = 0, ulong sectors = 0) @nogc nothrow
    {
        this = DiskFilesystem.init;
        Volume view;
        auto result = view.attach(device, first, sectors);
        if (result != Result.ok)
            return result;
        ubyte[512] boot;
        result = view.read(0, boot[]);
        if (result != Result.ok)
            return result;
        FilesystemKind selected;
        if (boot[3 .. 11] == cast(const(ubyte)[]) "NTFS    ")
        {
            selected = FilesystemKind.ntfs;
            result = ntfs.mount(device, first, view.sectors);
        }
        else
        {
            ubyte[2] magic;
            result = view.read(1080, magic[]);
            if (result != Result.ok)
                return result;
            if (le16(magic[], 0) == 0xef53)
            {
                result = ext.mount(device, first, view.sectors);
                selected = ext.extents ? FilesystemKind.ext4
                    : ext.journal ? FilesystemKind.ext3 : FilesystemKind.ext2;
            }
            else if (boot[510] == 0x55 && boot[511] == 0xaa && le16(boot[], 11) == 512)
            {
                if (le16(boot[], 22) == 0)
                {
                    selected = FilesystemKind.fat32;
                    result = fat32.mount(device, first, view.sectors);
                }
                else
                {
                    selected = FilesystemKind.fat16;
                    // FAT16 owns a device bounded to the selected partition end.
                    device.sectors = first + view.sectors;
                    result = fat16.mount(device, first);
                }
            }
            else
                return Result.unsupported;
        }
        if (result == Result.ok)
            kind_ = selected;
        return result;
    }

    ulong endSector() const @nogc nothrow
    {
        final switch (kind_)
        {
        case FilesystemKind.none: return 0;
        case FilesystemKind.fat16: return fat16.endSector();
        case FilesystemKind.fat32: return fat32.endSector();
        case FilesystemKind.ntfs: return ntfs.endSector();
        case FilesystemKind.ext2, FilesystemKind.ext3, FilesystemKind.ext4: return ext.endSector();
        }
    }

    Result read(scope const(char)[] path, ulong offset, ubyte[] output, out size_t count) @nogc nothrow
    {
        count = 0;
        if (!validDiskPath(path))
            return Result.invalid;
        final switch (kind_)
        {
        case FilesystemKind.none: return Result.invalid;
        case FilesystemKind.fat16: return fat16.read(path[1 .. $], offset, output, count);
        case FilesystemKind.fat32: return fat32.read(path, offset, output, count);
        case FilesystemKind.ntfs: return ntfs.read(path, offset, output, count);
        case FilesystemKind.ext2, FilesystemKind.ext3, FilesystemKind.ext4:
            return ext.read(path, offset, output, count);
        }
    }

    Result write(const(char)[] path, ulong offset, const(ubyte)[] input, out size_t count) @nogc nothrow
    {
        count = 0;
        return kind_ == FilesystemKind.none || !validDiskPath(path) ? Result.invalid : Result.unsupported;
    }
}
