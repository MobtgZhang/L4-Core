module arch.platform;
import abi.bootinfo;
import kernel.memory.physical;
import servers.device_manager.service : Resource, ResourceKind;
import drivers.uart.console : line;

extern (C) void arch_test_exit(uint code) @nogc nothrow;
extern (C) void finish_on_stack(ubyte* stack) @nogc nothrow;
align(16) private __gshared ubyte[16 * 1024] finishStack;

void finishOnKernelStack() @nogc nothrow
{
    finish_on_stack(finishStack.ptr + finishStack.length);
}

// The only architecture selection point used by generic kernel initialization.
version (X86_64)
{
    import arch.x86_64.machine;
    import arch.x86_64.smp;
    public import arch.x86_64.smp : kickUserCpu;

    enum consoleResource = Resource(ResourceKind.port, 0x3f8, 8);
}
else version (RISCV64)
{
    import arch.riscv64.machine;
    import arch.riscv64.smp;
    public import arch.riscv64.smp : kickUserCpu;

    enum consoleResource = Resource(ResourceKind.mmio, 0x10000000, 256);
}
else version (AArch64)
{
    import arch.aarch64.machine;
    import arch.aarch64.smp;
    public import arch.aarch64.machine : kickUserCpu;

    enum consoleResource = Resource(ResourceKind.mmio, 0x09000000, 4096);
}
else version (LoongArch64)
{
    import arch.loongarch64.machine;
    import arch.loongarch64.smp;
    public import arch.loongarch64.smp : kickUserCpu;

    enum consoleResource = Resource(ResourceKind.mmio, 0x1fe001e0, 8);
}

void startPlatform(ref PhysicalAllocator allocator, BootInfo* info) @nogc nothrow
{
    import tests.smp : smpWorkTest;
    initializeSmp(allocator, info);
    smpWorkTest();
    runUsers(allocator, info);
}
