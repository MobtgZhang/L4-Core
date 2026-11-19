module kernel.main;
import abi.bootinfo;
import abi.native;
import kernel.memory.physical;
import drivers.uart.console;
import tests.contracts;
import tests.storage : storageTest;
import arch.clock : initializeClock;
import drivers.video.vga : VgaDisplay;
import servers.vfs.service;
import servers.vfs.initrd;
import servers.device_manager.service;

__gshared PhysicalAllocator physical;
__gshared Vfs rootfs;
__gshared DeviceManager deviceManager;
__gshared VgaDisplay display;
extern (C) void arch_halt() @nogc nothrow;
extern (C) void arch_test_exit(uint code) @nogc nothrow;
import arch.platform : startPlatform, consoleResource;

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
    auto displayResult = display.initialize(info);
    if (displayResult != Result.ok)
        panic("native VGA display initialization");
    if (display.showBoot() != Result.ok)
        panic("native VGA framebuffer readback");
    line("PASS native VGA mode programmed after ExitBootServices");
    line("PASS native VGA framebuffer readback");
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
    if (info.initrdSize > 8 * 1024 * 1024 || mountTar(rootfs, (cast(const(ubyte)*) info.initrdBase)[0 .. cast(
                size_t) info.initrdSize]) != Result.ok)
        panic("initrd USTAR");
    ubyte[128] buffer;
    size_t count;
    if (rootfs.read("/etc/motd", 0, buffer[], count) != Result.ok)
        panic("initrd motd");
    write(cast(const(char)[]) buffer[0 .. count]);
    line("PASS initrd filesystem mounted");
    Resource[1] serial = [consoleResource];
    if (deviceManager.register_(1, serial[], null, &deviceWrite, 0) != Result.ok || deviceManager.bind(1, 1) != Result
            .ok)
        panic("serial driver binding");
    if (deviceManager.write(1, 1, 0, cast(const(ubyte)[]) "PASS managed console IO\n", count) != Result.ok)
        panic("console IO");
    if (!initializeClock())
        panic("platform monotonic clock");
    storageTest(physical, rootfs);
    startPlatform(physical, info);
    arch_halt();
}

void panic(scope const(char)[] message) @nogc nothrow
{
    write("PANIC: ");
    line(message);
    arch_halt();
}
