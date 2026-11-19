module boot.common.elf;
import abi.bootinfo;
import abi.native;

struct ElfHeader
{
    ubyte[16] ident;
    ushort type, machine;
    uint version_;
    ulong entry, programOffset, sectionOffset;
    uint flags;
    ushort headerSize, programSize, programCount, sectionSize, sectionCount, stringIndex;
}

struct ProgramHeader
{
    uint type, flags;
    ulong offset, virtual_, physical, fileSize, memorySize, alignment;
}

struct ElfPlan
{
    ulong base, end, entry;
    ushort count;
    ProgramHeader[32] segments;
}

static assert(ElfHeader.sizeof == 64);
static assert(ProgramHeader.sizeof == 56);
public import arch.target : elfMachine;

Result inspectElf(const(ubyte)[] image, out ElfPlan plan) @nogc nothrow
{
    plan = ElfPlan.init;
    if (image.length < ElfHeader.sizeof)
        return Result.invalid;
    auto h = cast(const ElfHeader*) image.ptr;
    if (h.ident[0 .. 7] != [0x7f, 'E', 'L', 'F', 2, 1, 1] || h.type != 2 || h.machine != elfMachine || h.version_ != 1 || h
            .headerSize != 64 ||
            !h.programCount || h.programCount > 32 || h.programSize != 56 || h.programOffset > image.length || h
            .programCount * 56UL > image.length - h.programOffset)
        return Result.invalid;
    plan.base = ulong.max;
    bool executable;
    for (uint i; i < h.programCount; ++i)
    {
        auto p = cast(const ProgramHeader*)(image.ptr + cast(size_t) h.programOffset + i * 56);
        if (p.type == 2 || p.type == 3)
            return Result.unsupported;
        if (p.type != 1 || !p.memorySize)
            continue;
        if (p.physical != p.virtual_ || p.fileSize > p.memorySize || p.offset > image.length || p.fileSize > image
                .length - p.offset ||
                p.physical < 0x100000 || p.memorySize > 64 * 1024 * 1024 || p.physical > ulong.max - p.memorySize - 4095 ||
                (p.flags & 3) == 3 || !(p.flags & 4) || (p.alignment && ((p.alignment & (p.alignment - 1)) || (
                (p.physical - p.offset) & (p.alignment - 1)))))
            return Result.invalid;
        foreach (ref old; plan.segments[0 .. plan.count])
            if ((p.physical & ~4095UL) < ((old.physical + old.memorySize + 4095) & ~4095UL) && (old.physical & ~4095UL) < (
                    (p.physical + p.memorySize + 4095) & ~4095UL))
                return Result.invalid;
        plan.segments[plan.count++] = *p;
        auto start = p.physical & ~4095UL, end = (p.physical + p.memorySize + 4095) & ~4095UL;
        if (start < plan.base)
            plan.base = start;
        if (end > plan.end)
            plan.end = end;
        if ((p.flags & 1) && h.entry >= p.physical && h.entry - p.physical < p.fileSize)
            executable = true;
    }
    if (!plan.count || !executable || plan.end - plan.base > 64 * 1024 * 1024)
        return Result.invalid;
    plan.entry = h.entry;
    return Result.ok;
}
