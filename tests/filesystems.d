module tests.filesystems;

import abi.native : Result;
import drivers.block.device;
import servers.vfs.disk;
import servers.vfs.service : Vfs, NodeKind;
import servers.storage.partition : Partition;
import core.stdc.stdio : FILE, fopen, fclose, fseek, ftell, fread, printf;
import core.stdc.string : strlen;

private Result diskRead(ulong context, ulong sector, ubyte[] output) @nogc nothrow
{
    auto file = cast(FILE*) context;
    if (fseek(file, cast(long)(sector * 512), 0) != 0 || fread(output.ptr, 1, 512, file) != 512)
        return Result.io;
    return Result.ok;
}

private uint failures;
private void check(bool condition, const(char)[] name) @nogc nothrow
{
    if (!condition)
    {
        ++failures;
        printf("FAIL %.*s\n", cast(int) name.length, name.ptr);
    }
}

extern(C) int main(int argc, char** argv) @nogc nothrow
{
    if (argc != 3 && argc != 4)
        return 2;
    auto file = fopen(argv[1], "rb");
    if (file is null)
        return 2;
    fseek(file, 0, 2);
    ulong bytes = ftell(file);
    auto device = BlockDevice(cast(ulong) file, bytes / 512, &diskRead, null);
    auto expected = cast(FilesystemKind)(argv[2][0] - '0');
    DiskFilesystem fs;
    auto status = fs.mount(device);
    printf("mount result=%d kind=%d expected=%d\n", status, fs.kind, expected);
    if (expected == FilesystemKind.none)
    {
        check(status != Result.ok && fs.kind == FilesystemKind.none, "malformed volume rejected");
        fclose(file);
        return failures ? 1 : 0;
    }
    check(status == Result.ok && fs.kind == expected, "filesystem type and mount");
    if (status != Result.ok)
        return 1;
    ubyte[17003] output;
    size_t count;
    if (argc == 4)
    {
        auto path = argv[3][0 .. strlen(argv[3])];
        status = fs.read(path, 0, output[], count);
        printf("corrupt file result=%d count=%zu\n", status, count);
        check(status != Result.ok && count == 0, "malformed file metadata rejected");
        fclose(file);
        return failures ? 1 : 0;
    }
    check(fs.read("/README.TXT", 0, output[], count) == Result.ok
            && output[0 .. count] == cast(const(ubyte)[]) "D-L4 filesystem integration\n", "small file");
    check(fs.read("/EMPTY", 0, output[], count) == Result.ok && count == 0, "empty file");
    check(fs.read("/missing", 0, output[], count) == Result.notFound && count == 0, "missing file");
    check(fs.read("/../README.TXT", 0, output[], count) == Result.invalid, "path traversal");
    check(fs.read("/README.TXT", ulong.max, output[], count) == Result.ok && count == 0,
            "EOF offset overflow");
    check(fs.write("/README.TXT", 0, output[], count) == Result.unsupported && count == 0,
            "read-only mount rejects writes");
    // Crossing unaligned sectors, clusters, extents and indirect block levels.
    ulong offset;
    while (offset < 400123)
    {
        status = fs.read("/LARGE.BIN", offset, output[], count);
        if (status != Result.ok || count == 0)
        {
            printf("large file failed at %llu result=%d count=%zu\n", offset, status, count);
            check(false, "large file read");
            break;
        }
        bool matches = count <= 400123 - offset;
        foreach (index; 0 .. count)
            matches = matches && output[index] == ((offset + index) * 17 + 3) % 251 + 1;
        check(matches, "large file content");
        offset += count;
    }
    if (expected >= FilesystemKind.ext2)
    {
        check(fs.read("/etc/motd", 0, output[], count) == Result.ok
                && output[0 .. count] == cast(const(ubyte)[]) "Nested EXT directory\n", "nested directory");
        check(fs.read("/Case.txt", 0, output[], count) == Result.ok && count == 1 && output[0] == 'A'
                && fs.read("/case.txt", 0, output[], count) == Result.ok && count == 1 && output[0] == 'a',
                "case-sensitive filenames");
        check(fs.read("/SPARSE", 8191, output[0 .. 4], count) == Result.ok && count == 4
                && output[0 .. 4] == [0, 0, 0, 0], "sparse hole");
        check(fs.read("/SPARSE", 32767, output[0 .. 2], count) == Result.ok && count == 2
                && output[0] == 0 && output[1] == 'S', "sparse data boundary");
    }
    if (expected == FilesystemKind.ext2 || expected == FilesystemKind.ext3)
    {
        Vfs root;
        root.initialize();
        Partition whole = Partition(0, device.sectors, 0, 0);
        check(root.mountRootPartition(device, whole) == Result.ok, "VFS EXT2/3 partition root transition");
        check(root.read("/README.TXT", 0, output[], count) == Result.ok
                && output[0 .. count] == cast(const(ubyte)[]) "D-L4 filesystem integration\n",
                "VFS EXT2/3 root read");
        check(root.write("/README.TXT", 0, output[], count) == Result.unsupported && count == 0,
                "EXT2/3 root mutation contract");
    }
    if (expected == FilesystemKind.ext4)
    {
        Vfs root;
        root.initialize();
        check(root.mountRoot(device) == Result.ok, "VFS EXT4 root transition");
        check(root.read("/LARGE.BIN", 8191, output[], count) == Result.ok && count == output.length,
                "VFS streams beyond RAM node limit");
        check(root.write("/etc/motd", 0, output[], count) == Result.unsupported && count == 0
                && root.create("/temporary", NodeKind.file) == Result.unsupported
                && root.remove("/etc/motd") == Result.unsupported, "EXT4 root mutation contract");
        auto truncated = device;
        truncated.sectors = 2;
        check(root.mountRoot(truncated) != Result.ok && root.read("/etc/motd", 0, output[], count) == Result.ok,
                "failed root transition preserves previous mount");
    }
    if (expected == FilesystemKind.fat32)
        check(fs.read("/ETC/MOTD", 0, output[], count) == Result.ok
                && output[0 .. count] == cast(const(ubyte)[]) "Nested EXT directory\n", "FAT32 nested directory");
    auto bad = device;
    bad.sectors = 2;
    check(fs.mount(bad) != Result.ok && fs.kind == FilesystemKind.none
            && fs.read("/README.TXT", 0, output[], count) == Result.invalid, "failed remount clears state");
    fclose(file);
    printf("FILESYSTEM TESTS: %u failures\n", failures);
    return failures ? 1 : 0;
}
