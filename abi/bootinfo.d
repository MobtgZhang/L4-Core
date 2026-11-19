module abi.bootinfo;

// Native little-endian BootInfo v1. Addresses are physical, identity mapped at handoff.
enum ulong bootMagic = 0x314F464E49344C44UL; // DL4INFO1
enum uint bootVersion = 1;
enum ulong pageSize = 4096;
public import abi.platform : Architecture;
public import arch.target : architecture;

struct MemoryRegion
{
    ulong base, length;
    uint kind, reserved;
    ulong attributes;
}

struct BootInfo
{
    ulong magic;
    uint version_, size;
    Architecture arch;
    uint flags;
    ulong memoryMap;
    uint memoryCount, memoryStride;
    ulong kernelBase, kernelSize;
    ulong initrdBase, initrdSize;
    ulong acpi, deviceTree;
    ulong bootCpu;
    ulong reservedBase, reservedSize;
    ulong framebuffer, framebufferSize;
    uint width, height, pixelsPerLine, pixelFormat;
    ulong apTrampoline;
}

static assert(MemoryRegion.sizeof == 32);
static assert(BootInfo.sizeof == 152);
static assert(BootInfo.memoryMap.offsetof == 24);
static assert(BootInfo.kernelBase.offsetof == 40);

bool validBootInfo(const BootInfo* b) @nogc nothrow
{
    return b !is null && b.magic == bootMagic && b.version_ == bootVersion &&
        b.size == BootInfo.sizeof && b.arch == architecture &&
        b.memoryStride == MemoryRegion.sizeof && b.memoryCount > 0 &&
        b.memoryCount <= 1024 && b.memoryMap != 0;
}
