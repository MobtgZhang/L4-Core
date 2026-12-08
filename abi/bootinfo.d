module abi.bootinfo;

// Native little-endian BootInfo v1. Addresses are physical, identity mapped at handoff.
enum ulong bootMagic = 0x314F464E49344C44UL; // DL4INFO1
enum uint bootVersion = 1;
enum ulong pageSize = 4096;
enum ulong maxInitrdBytes = 8 * 1024 * 1024;
public import abi.platform : Architecture;
public import arch.target : architecture;

enum MemoryKind : uint
{
    loaderCode = 1,
    loaderData = 2,
    conventional = 7
}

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

ulong initrdAllocationBytes(const BootInfo* info) @nogc nothrow
{
    if (!validBootInfo(info) || !info.initrdBase || info.initrdBase % pageSize
            || !info.initrdSize || info.initrdSize > maxInitrdBytes)
        return 0;
    auto bytes = (info.initrdSize + pageSize - 1) & ~(pageSize - 1);
    auto base = info.initrdBase;
    if (base > ulong.max - bytes || overlaps(info.kernelBase, info.kernelSize, base, bytes)
            || overlaps(info.reservedBase, info.reservedSize, base, bytes)
            || overlaps(info.apTrampoline, info.apTrampoline ? pageSize : 0, base, bytes)
            || overlaps(info.framebuffer, info.framebufferSize, base, bytes))
        return 0;
    auto map = cast(const MemoryRegion*) info.memoryMap;
    foreach (ref region; map[0 .. info.memoryCount])
        if (region.kind == MemoryKind.loaderData && region.base <= base
                && region.length <= ulong.max - region.base && base + bytes <= region.base + region.length)
            return bytes;
    return 0;
}

private bool overlaps(ulong first, ulong firstBytes, ulong second, ulong secondBytes) @nogc nothrow
{
    if (!firstBytes || !secondBytes)
        return false;
    return first < second ? second - first < firstBytes : first - second < secondBytes;
}
