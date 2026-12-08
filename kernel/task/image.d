module kernel.task.image;
import kernel.memory.direct : ramAddress;

import abi.native : Result;
import arch.target : bootstrapUserBase;
import boot.common.elf : ElfPlan, inspectElf;
import kernel.memory.physical : PhysicalAllocator;
import kernel.memory.space : UserMemory, EncodeUserPage, initialMappingLimit;
import kernel.memory.virtual_ : Mapping, MapFlags;

enum bootstrapImageBytes = 0xa000;
enum bootstrapStackOffset = bootstrapImageBytes + 4096;
enum bootstrapStackPages = 4;
enum bootstrapStackTop = bootstrapStackOffset + 4096 * bootstrapStackPages;

align(8) private __gshared ubyte[64 * 1024] staged;
private __gshared ElfPlan stagedPlan;
alias SyncExecutable = extern (C) void function(ulong, ulong) @nogc nothrow;
alias ReadExecutable = Result delegate(scope const(char)[], ulong, ubyte[], out size_t) @nogc nothrow;

Result inspectBootstrapImage(const(ubyte)[] image, ulong base, out ElfPlan plan) @nogc nothrow
{
    auto result = inspectElf(image, plan);
    if (result != Result.ok)
        return result;
    if (plan.base < base || plan.end - base > bootstrapImageBytes
            || plan.count >= initialMappingLimit)
        return Result.unsupported;
    foreach (ref segment; plan.segments[0 .. plan.count])
        if ((segment.virtual_ & 4095) || (segment.flags & ~7U))
            return Result.unsupported;
    return Result.ok;
}

Result stageUserImage(scope ReadExecutable read, scope const(char)[] path) @nogc nothrow
{
    stagedPlan = ElfPlan.init;
    size_t count;
    auto result = read(path, 0, staged[], count);
    if (result != Result.ok)
        return result;
    if (count == staged.length)
    {
        ubyte[1] tail;
        size_t extra;
        result = read(path, count, tail[], extra);
        if (result != Result.ok)
            return result;
        if (extra)
            return Result.exhausted;
    }
    ElfPlan plan;
    result = inspectBootstrapImage(staged[0 .. count], bootstrapUserBase, plan);
    if (result != Result.ok)
        return result;
    stagedPlan = plan;
    return Result.ok;
}

Result loadUserImage(ref PhysicalAllocator allocator, ref UserMemory memory,
        EncodeUserPage encode, out ulong entry, SyncExecutable sync = null) @nogc nothrow
{
    if (!stagedPlan.count)
        return Result.notFound;

    Mapping[initialMappingLimit] mappings;
    size_t count;
    scope (exit)
        if (!entry)
            foreach (ref mapping; mappings[0 .. count])
                allocator.release(mapping.pa, mapping.pages);

    foreach (ref segment; stagedPlan.segments[0 .. stagedPlan.count])
    {
        ulong physical;
        ulong pages = (segment.memorySize + 4095) / 4096;
        auto result = memory.allocateFrameRange(pages, physical);
        if (result != Result.ok)
            return result;
        uint flags = MapFlags.read;
        if (segment.flags & 2)
            flags |= MapFlags.write;
        if (segment.flags & 1)
            flags |= MapFlags.execute;
        mappings[count++] = Mapping(segment.virtual_, physical, pages, flags);
        auto target = (cast(ubyte*) ramAddress(physical))[0 .. pages * 4096];
        target[0 .. segment.fileSize] = staged[segment.offset .. segment.offset + segment.fileSize];
        target[segment.fileSize .. $] = 0;
        if (sync !is null && (flags & MapFlags.execute))
            sync(cast(ulong) target.ptr, target.length);
    }

    ulong stack;
    auto result = memory.allocateFrameRange(bootstrapStackPages, stack);
    if (result != Result.ok)
        return result;
    (cast(ubyte*) ramAddress(stack))[0 .. 4096 * bootstrapStackPages] = 0;
    mappings[count++] = Mapping(bootstrapUserBase + bootstrapStackOffset, stack, bootstrapStackPages,
        MapFlags.read | MapFlags.write);
    result = memory.installInitial(mappings[0 .. count], encode);
    if (result != Result.ok)
        return result;
    entry = stagedPlan.entry;
    return Result.ok;
}
