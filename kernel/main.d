module kernel.main;
import abi.bootinfo;
import abi.native;
import kernel.memory.physical;
import kernel.memory.device : retainDeviceWindow;
import kernel.memory.direct : activateRamAliases;
import drivers.uart.console;
import tests.contracts;
import tests.storage : storageTest;
import arch.clock : initializeClock;
import drivers.video.vga : VgaDisplay;
import servers.vfs.service;
import servers.vfs.initrd;
import servers.device_manager.service;
import kernel.task.services;
import kernel.task.image : stageUserImage;
import servers.storage.service;

__gshared PhysicalAllocator physical;
__gshared Vfs rootfs;
__gshared DeviceManager deviceManager;
__gshared VgaDisplay display;
__gshared StorageService storage;
private __gshared bool ramVerified;
extern (C) void arch_halt() @nogc nothrow;
extern (C) void arch_test_exit(uint code) @nogc nothrow;
import arch.platform : startPlatform, consoleResource;

private void mirrorConsole(const(ubyte)[] bytes) @nogc nothrow
{
    display.writeConsole(bytes);
}

private void initializeDisplay(const BootInfo* info) @nogc nothrow
{
    if (display.initialize(info) == Result.ok && display.showBoot() == Result.ok
            && retainDeviceWindow(display.physicalAddress, 1024 * 768 * 4) == Result.ok)
    {
        consoleMirror = &mirrorConsole;
        line("PASS native VGA mode programmed after ExitBootServices");
        line("PASS native VGA framebuffer readback");
        return;
    }
    if (display.screen.attach(info.framebuffer, info.framebufferSize, info.width,
            info.height, info.pixelsPerLine, info.pixelFormat) == Result.ok
            && display.showBoot(true) == Result.ok
            && retainDeviceWindow(info.framebuffer, cast(ulong) info.pixelsPerLine * info.height * 4) == Result.ok)
    {
        consoleMirror = &mirrorConsole;
        line("Console uses the UEFI framebuffer handoff");
        return;
    }
    line("Console uses serial only");
}

extern (C) void kernel_main(BootInfo* info) @nogc nothrow
{
    line("D-L4 KERNEL ENTER");
    if (!validBootInfo(info))
        panic("BootInfo ABI mismatch");
    write("architecture=");
    hex(cast(ulong) architecture);
    write(" kernel=");
    hex(info.kernelBase);
    write("\n");
    initializeDisplay(info);
    if (physical.initialize(info) != Result.ok)
        panic("physical memory map");
    write("PMM available pages=");
    hex(physical.available);
    write("\n");
    ulong frame;
    if (physical.allocate(1, frame) != Result.ok)
        panic("PMM allocation");
    (cast(ulong*) frame)[0] = 0x123456789abcdef0UL;
    if ((cast(ulong*) frame)[0] != 0x123456789abcdef0UL || physical.release(frame, 1) != Result.ok)
        panic("PMM physical access");
    line("PASS physical page allocation on hardware");
    if (contracts(&line))
        panic("contract tests");
    line("CONTRACT TESTS PASS");
    rootfs.initialize();
    auto initrdBytes = initrdAllocationBytes(info);
    if (!initrdBytes)
        panic("initrd physical range");
    if (mountTar(rootfs, (cast(const(ubyte)*) info.initrdBase)[0 .. cast(size_t) info.initrdSize]) != Result.ok)
        panic("initrd USTAR");
    ubyte[128] buffer;
    size_t count;
    if (rootfs.read("/etc/motd", 0, buffer[], count) != Result.ok)
        panic("initrd motd");
    write(cast(const(char)[]) buffer[0 .. count]);
    line("PASS initrd filesystem mounted");
    if (physical.add(info.initrdBase, initrdBytes) != Result.ok)
        panic("initrd physical page reclamation");
    line("PASS initrd backing reclaimed after VFS import");
    Resource[1] serial = [consoleResource];
    if (deviceManager.register_(1, serial[], null, &deviceWrite, 0) != Result.ok || deviceManager.bind(1, systemDeviceOwner) != Result
            .ok)
        panic("serial driver binding");
    if (deviceManager.write(1, systemDeviceOwner, 0, cast(const(ubyte)[]) "PASS managed console IO\n", count) != Result.ok)
        panic("console IO");
    if (!initializeClock())
        panic("platform monotonic clock");
    auto storageResult = storage.initialize(physical, deviceManager, rootfs);
    if (storageResult != Result.ok)
    {
        write("Storage phase: ");
        write(storage.transport.initializationPhase);
        write(" result=");
        hex(cast(ulong) storageResult);
        write("\n");
        panic("managed EXT4 storage initialization");
    }
    line("PASS VirtIO PCI block device initialized");
    line("PASS managed block driver resource ownership");
    storageTest(storage, rootfs);
    if (stageUserImage(&rootfs.readRoot, "/boot/init.elf") != Result.ok)
        panic("bootstrap user ELF from root filesystem");
    line("PASS bootstrap user ELF validated and loaded from EXT4");
    if (rootfs.mountMemory("/tmp") != Result.ok)
        panic("writable RAM mount");
    systemServices.filesystem = &rootfs;
    systemServices.devices = &deviceManager;
    if (storage.rootPartition.sectors && systemServices.attachRootVolume(storage.interface_(),
            storage.rootPartition.first, storage.rootPartition.sectors) != Result.ok)
        panic("attach read-only root partition authority");
    startPlatform(physical, info);
    arch_halt();
}

void panic(scope const(char)[] message) @nogc nothrow
{
    write("PANIC: ");
    line(message);
    arch_halt();
}

void verifyDirectMap() @nogc nothrow
{
    if (ramVerified)
        return;
    ulong highest;
    if (!activateRamAliases(physical, highest))
        panic("direct RAM map");
    write("PASS supervisor direct RAM map highest free page=");
    hex(highest);
    write("\n");
    ramVerified = true;
}
