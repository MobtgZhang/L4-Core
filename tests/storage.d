module tests.storage;

import abi.native;
import servers.storage.service;
import drivers.uart.console;
import kernel.main : panic;
import kernel.memory.physical;
import servers.storage.partition : PartitionScheme, testScratchGuid, testScratchMarker;
import servers.vfs.disk;
import servers.vfs.service : Vfs;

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
    foreach (ref partition; service.partitions.partitions[0 .. service.partitions.count])
        if (partition.typeGuid == testScratchGuid)
        {
            if (scratch)
                panic("ambiguous storage test scratch partition");
            scratch = partition.first;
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
}
