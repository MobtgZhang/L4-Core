module arch.platform;
import abi.bootinfo;
import kernel.memory.physical;
import servers.device_manager.service : Resource, ResourceKind;
import drivers.uart.console : line;

extern (C) void arch_test_exit(uint code) @nogc nothrow;

// The only architecture selection point used by generic kernel initialization.
version (X86_64)
{
    import arch.x86_64.machine;
    import arch.x86_64.smp;

    enum consoleResource = Resource(ResourceKind.port, 0x3f8, 8);
    void startPlatform(ref PhysicalAllocator allocator, BootInfo* info) @nogc nothrow
    {
        initializeSmp(allocator, info);
        runUsers(allocator, info);
    }
}
else version (RISCV64)
{
    import arch.riscv64.machine;
    import arch.riscv64.smp;

    enum consoleResource = Resource(ResourceKind.mmio, 0x10000000, 256);
    void startPlatform(ref PhysicalAllocator allocator, BootInfo* info) @nogc nothrow
    {
        initializeSmp(allocator, info);
        runUsers(allocator, info);
    }
}
else version (AArch64)
{
    import arch.aarch64.machine;
    import arch.aarch64.smp;

    enum consoleResource = Resource(ResourceKind.mmio, 0x09000000, 4096);
    void startPlatform(ref PhysicalAllocator allocator, BootInfo* info) @nogc nothrow
    {
        initializeSmp(allocator, info);
        runUsers(allocator, info);
    }
}
else version (LoongArch64)
{
    import arch.loongarch64.machine;
    import arch.loongarch64.smp;

    enum consoleResource = Resource(ResourceKind.mmio, 0x1fe001e0, 8);
    void startPlatform(ref PhysicalAllocator allocator, BootInfo* info) @nogc nothrow
    {
        initializeSmp(allocator, info);
        runUsers(allocator, info);
    }
}
