module tests.storage;

import abi.native;
import servers.storage.service;
import drivers.uart.console;
import kernel.main : panic;
import kernel.memory.physical;
import drivers.block.device : BlockDevice;
import servers.storage.partition : Partition, PartitionScheme, persistentDataGuid, testScratchGuid, testScratchMarker,
    testFatGuid;
import servers.vfs.disk;
import servers.vfs.persistent : PersistentFiles;
import servers.vfs.service : NodeKind, Vfs;

private void testPersistent(BlockDevice disk, Partition data, ref Vfs root) @nogc nothrow
{
    enum path = "/data/.l4-core-storage-test";
    auto message = cast(const(ubyte)[]) "Persistent VirtIO data\n";
    if (root.create(path, NodeKind.file) != Result.ok)
        panic("persistent volume test file creation");
    size_t count;
    auto writeResult = root.write(path, 0, message, count);
    bool matches;
    if (writeResult == Result.ok && count == message.length)
    {
        PersistentFiles remounted;
        ubyte[32] readback;
        ulong bytes;
        matches = remounted.mount(disk, data.first, data.sectors) == Result.ok
            && remounted.read(path, 0, readback[], count, &bytes) == Result.ok
            && bytes == message.length && readback[0 .. count] == message;
    }
    auto removeResult = root.remove(path);
    if (!matches || removeResult != Result.ok)
        panic("persistent volume write/remount/remove");
    line("PASS persistent data file remounted through managed VirtIO");
}

private enum fatMount = "/.l4-core-fat-test";
private enum fatPath = fatMount ~ "/FIXTURE.BIN";
private enum fatFixtureSize = 3072;
private enum fatWriteOffset = 1003;
private enum fatWriteSize = 96;

private ubyte fixtureByte(size_t index) @nogc nothrow
{
    return cast(ubyte)(index * 17 + 0x5a);
}

private bool verifyFatFixture(ref Vfs root, bool modified) @nogc nothrow
{
    ubyte[512] buffer;
    foreach (offset; 0 .. fatFixtureSize / buffer.length)
    {
        size_t count;
        ulong bytes;
        size_t base = offset * buffer.length;
        if (root.read(fatPath, base, buffer[], count, &bytes) != Result.ok
                || count != buffer.length || bytes != fatFixtureSize)
            return false;
        foreach (index, value; buffer[])
        {
            size_t position = base + index;
            ubyte expected = fixtureByte(position);
            if (modified && position >= fatWriteOffset && position < fatWriteOffset + fatWriteSize)
                expected ^= 0xa5;
            if (value != expected)
                return false;
        }
    }
    return true;
}

private void testFat(BlockDevice disk, Partition partition, ref Vfs root) @nogc nothrow
{
    if (root.mountPartition(fatMount, disk, partition) != Result.ok)
        panic("FAT fixture read-only mount");
    bool fixtureMatches = verifyFatFixture(root, false);
    if (fixtureMatches)
    {
        size_t count;
        if (root.write(fatPath, 0, [0x00], count) != Result.unsupported || count)
            panic("FAT fixture default write protection");
    }
    if (root.unmount(fatMount) != Result.ok)
        panic("FAT fixture read-only unmount");
    if (!fixtureMatches)
        return;

    ubyte[fatWriteSize] original, patch;
    foreach (index; 0 .. patch.length)
    {
        original[index] = fixtureByte(fatWriteOffset + index);
        patch[index] = original[index] ^ 0xa5;
    }
    size_t count;
    if (root.mountPartition(fatMount, disk, partition, DiskAccess.overwrite) != Result.ok)
        panic("FAT fixture writable mount");
    auto written = root.write(fatPath, fatWriteOffset, patch[], count);
    bool complete = written == Result.ok && count == patch.length;
    if (root.unmount(fatMount) != Result.ok
            || root.mountPartition(fatMount, disk, partition, DiskAccess.overwrite) != Result.ok)
        panic("FAT fixture writable remount");
    bool persisted = complete && verifyFatFixture(root, true);
    auto restored = root.write(fatPath, fatWriteOffset, original[], count);
    if (root.unmount(fatMount) != Result.ok || root.mountPartition(fatMount, disk, partition) != Result.ok)
        panic("FAT fixture restore remount");
    bool verified = verifyFatFixture(root, false);
    if (root.unmount(fatMount) != Result.ok || !persisted || !verified
            || restored != Result.ok || count != original.length)
        panic("FAT fixture overwrite, remount and restore");
    line("PASS FAT16 overwrite flushed remounted and restored through managed VirtIO");
}

// The production service owns hardware and mounts; this module only verifies it.
void storageTest(ref StorageService service, ref Vfs root) @nogc nothrow
{
    auto storage = &service.transport;
    auto disk = service.interface_();
    Result result;
    DiskFilesystem filesystem;
    if (filesystem.mount(disk, service.rootPartition.first, service.rootPartition.sectors) != Result.ok)
        panic("EXT4 root volume");
    if (filesystem.kind != FilesystemKind.ext4)
        panic("default EXT4 root mount");
    ubyte[128] contents;
    size_t count;
    if (root.read("/etc/motd", 0, contents[], count) != Result.ok
            || contents[0 .. count] != cast(const(ubyte)[]) "D-L4 persistent EXT4 root filesystem\n")
        panic("EXT4 root file content");
    line("PASS default EXT4 root mounted from hardware block device");
    if (service.partitions.scheme == PartitionScheme.gpt)
        line("PASS EXT4 root selected from validated primary and backup GPT");
    if (storage.pciFunction >> 8)
        line("PASS VirtIO root disk discovered behind a PCI bridge");
    if (service.discardedCandidates)
        line("PASS VirtIO root selected after discarding a non-root disk");
    // Full fonts stay on disk. Read beyond the old 2 KiB RAM-node limit to
    // ensure VFS streams file data rather than silently truncating it at mount.
    foreach (path; ["/usr/share/fonts/SarasaMonoSC-Regular.ttf",
                    "/usr/share/fonts/IosevkaTerm-Regular.ttf",
                    "/usr/share/fonts/IBMPlexMono-Regular.ttf",
                    "/usr/share/fonts/RecursiveMonoLnrSt-Regular.ttf"])
    {
        if (root.read(path, 0, contents[0 .. 4], count) != Result.ok || count != 4
                || contents[0 .. 4] != [0, 1, 0, 0]
                || root.read(path, 8191, contents[], count) != Result.ok || count != contents.length)
            panic("installed system font read");
    }
    line("PASS four system font families streamed from EXT4 root");

    ulong scratch;
    Partition data, fat;
    foreach (ref partition; service.partitions.partitions[0 .. service.partitions.count])
    {
        if (partition.typeGuid == testScratchGuid)
        {
            if (scratch)
                panic("ambiguous storage test scratch partition");
            scratch = partition.first;
        }
        if (partition.typeGuid == persistentDataGuid)
            data = partition;
        if (partition.typeGuid == testFatGuid)
        {
            if (fat.sectors)
                panic("ambiguous FAT test partition");
            fat = partition;
        }
    }
    if (!scratch)
        return;
    ubyte[512] original, pattern, readback;
    foreach (index; 0 .. pattern.length)
        pattern[index] = cast(ubyte)(index ^ 0xa5);
    result = disk.read(scratch, original[]);
    if (result != Result.ok)
    {
        write("VirtIO scratch read result=");
        hex(cast(ulong) result);
        write(" used bytes=");
        hex(storage.lastDeviceLength);
        write(" status=");
        hex(storage.lastDeviceStatus);
        write(" submitted=");
        hex(storage.submitted);
        write(" consumed=");
        hex(storage.consumed);
        write(" capacity=");
        hex(storage.capacity);
        write("\n");
        panic("scratch original read");
    }
    if (original[0 .. testScratchMarker.length] != cast(const(ubyte)[]) testScratchMarker)
        return;
    auto writeResult = disk.write(scratch, pattern[]);
    auto flushResult = writeResult == Result.ok ? disk.flush() : writeResult;
    if (writeResult != Result.ok)
    {
        write("VirtIO write result=");
        hex(cast(ulong) writeResult);
        write(" used bytes=");
        hex(storage.lastDeviceLength);
        write(" status=");
        hex(storage.lastDeviceStatus);
        write("\n");
    }
    auto readResult = disk.read(scratch, readback[]);
    bool matches = readback[] == pattern[];
    // Restore even when verification fails, provided the transport still works.
    if (readResult != Result.ok || !matches)
    {
        write("VirtIO readback result=");
        hex(cast(ulong) readResult);
        write(" used bytes=");
        hex(storage.lastDeviceLength);
        write(" status=");
        hex(storage.lastDeviceStatus);
        write(" matches=");
        hex(matches);
        write(" submitted=");
        hex(storage.submitted);
        write(" consumed=");
        hex(storage.consumed);
        write("\n");
    }
    auto restoreResult = disk.write(scratch, original[]);
    auto restoreFlush = restoreResult == Result.ok ? disk.flush() : restoreResult;
    if (restoreResult != Result.ok)
    {
        write("VirtIO restore result=");
        hex(cast(ulong) restoreResult);
        write(" used bytes=");
        hex(storage.lastDeviceLength);
        write(" status=");
        hex(storage.lastDeviceStatus);
        write(" submitted=");
        hex(storage.submitted);
        write(" consumed=");
        hex(storage.consumed);
        write(" usedIndex=");
        hex(storage.lastUsedIndex);
        write(" deviceId=");
        hex(storage.lastDeviceId);
        write("\n");
    }
    if (writeResult != Result.ok || readResult != Result.ok || !matches
            || restoreResult != Result.ok || disk.read(scratch, readback[]) != Result.ok
            || readback[] != original[])
        panic("scratch sector write/read/restore");
    if (flushResult != restoreFlush || (flushResult != Result.ok && flushResult != Result.unsupported))
        panic("scratch sector flush");
    if (flushResult == Result.ok)
        line("PASS managed VirtIO block flush");
    line("PASS hardware block write read and restore");
    if (data.sectors)
        testPersistent(disk, data, root);
    if (fat.sectors)
        testFat(disk, fat, root);
}
