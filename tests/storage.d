module tests.storage;

import abi.native;
import drivers.virtio.block;
import drivers.uart.console;
import kernel.main : panic;
import kernel.memory.physical;
import servers.vfs.disk;
import servers.vfs.service : Vfs;

// Storage is exercised before installing the kernel's restricted page tables.
// The bootstrap driver and all its DMA buffers must outlive this operation.
private __gshared VirtioBlock storage;

void storageTest(ref PhysicalAllocator allocator, ref Vfs root) @nogc nothrow
{
    auto result = storage.initialize(allocator, 1);
    if (result != Result.ok)
    {
        write("VirtIO initialization phase: ");
        write(storage.initializationPhase);
        write(" result=");
        hex(cast(ulong) result);
        write("\n");
        panic("VirtIO data disk initialization");
    }
    line("PASS VirtIO PCI block device initialized");
    auto disk = storage.interface_();
    DiskFilesystem filesystem;
    if (filesystem.mount(disk) != Result.ok)
        panic("EXT4 root volume");
    if (filesystem.kind != FilesystemKind.ext4 || root.mountRoot(disk) != Result.ok)
        panic("default EXT4 root mount");
    ubyte[128] contents;
    size_t count;
    if (root.read("/etc/motd", 0, contents[], count) != Result.ok
            || contents[0 .. count] != cast(const(ubyte)[]) "D-L4 persistent EXT4 root filesystem\n")
        panic("EXT4 root file content");
    line("PASS default EXT4 root mounted from hardware block device");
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

    // qemu.py appends scratch space AFTER the BPB's volume extent. Never write
    // into a filesystem or the boot ESP as part of a destructive IO test.
    ulong scratch = disk.sectors - 1;
    if (scratch < filesystem.endSector())
        panic("data disk missing dedicated scratch sector");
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
    auto writeResult = disk.write(scratch, pattern[]);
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
        write("\n");
    }
    if (writeResult != Result.ok || readResult != Result.ok || !matches
            || restoreResult != Result.ok || disk.read(scratch, readback[]) != Result.ok
            || readback[] != original[])
        panic("scratch sector write/read/restore");
    line("PASS hardware block write read and restore");
}
