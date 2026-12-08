module kernel.memory.direct;

import abi.bootinfo : BootInfo, MemoryKind, MemoryRegion, initrdAllocationBytes, pageSize, validBootInfo;
import abi.native : Result;
import core.volatile : volatileLoad, volatileStore;
import kernel.memory.physical : PhysicalAllocator;

version (AArch64)
{
    private enum ulong directBase = 0xffff000000000000;
    private enum ulong physicalLimit = 1UL << 48;
}
else version (LoongArch64)
{
    private enum ulong directBase = 0x9000000000000000;
    private enum ulong physicalLimit = 1UL << 48;
}
else
{
    private enum ulong directBase = 0xffff800000000000;
    private enum ulong physicalLimit = 1UL << 47;
}

private __gshared bool ramAliasesActive;

ulong ramAddress(ulong physical) @nogc nothrow
{
    return ramAliasesActive ? directBase + physical : physical;
}

Result allocateRam(ref PhysicalAllocator allocator, ulong pages, ulong bootstrapCeiling,
        out ulong physical) @nogc nothrow
{
    if (ramAliasesActive && bootstrapCeiling < physicalLimit)
    {
        auto result = allocator.allocate(pages, physical, pageSize, physicalLimit, bootstrapCeiling);
        if (result != Result.exhausted)
            return result;
    }
    return allocator.allocate(pages, physical, pageSize, bootstrapCeiling);
}

private ulong tableEntry(ulong physical) @nogc nothrow
{
    version (RISCV64)
        return (physical >> 2) | 1;
    else
        return physical | 3;
}

private ulong tableAddress(ulong entry) @nogc nothrow
{
    version (RISCV64)
        return (entry & 0x003ffffffffffc00UL) << 2;
    else
        return entry & 0x0000fffffffff000UL;
}

private ulong dataEntry(ulong physical, int level) @nogc nothrow
{
    version (AArch64)
        return physical | (level ? 1UL : 3UL) | (3UL << 8) | (1UL << 10) | (3UL << 53);
    else version (RISCV64)
        return (physical >> 2) | 0xc7;
    else
        return physical | (level ? 0x83UL : 3UL) | (1UL << 63);
}

private Result mapRange(ref PhysicalAllocator allocator, ulong root, ulong first, ulong bytes,
        bool largeBlocks) @nogc nothrow
{
    if (!bytes || (first | bytes) % pageSize || first >= physicalLimit || bytes > physicalLimit - first)
        return Result.invalid;
    version (LoongArch64)
        return Result.ok;
    else
    {
        while (bytes)
        {
            int terminalLevel = 2;
            if (!largeBlocks || (first % (1UL << 30)) || bytes < (1UL << 30))
                terminalLevel = (first % (1UL << 21)) || bytes < (1UL << 21) ? 0 : 1;
            ulong address = directBase + first;
            ulong table = root;
            for (int level = 3; level > terminalLevel; --level)
            {
                auto entry = cast(ulong*) table + ((address >> (12 + level * 9)) & 511);
                if (!*entry)
                {
                    ulong child;
                    auto result = allocateTable(allocator, child);
                    if (result != Result.ok)
                        return result;
                    *entry = tableEntry(child);
                }
                else if (!isTable(*entry))
                    return Result.invalid;
                table = tableAddress(*entry);
            }
            auto leaf = cast(ulong*) table + ((address >> (12 + terminalLevel * 9)) & 511);
            if (*leaf)
                return Result.invalid;
            *leaf = dataEntry(first, terminalLevel);
            auto step = 1UL << (12 + terminalLevel * 9);
            first += step;
            bytes -= step;
        }
        return Result.ok;
    }
}

private bool isTable(ulong entry) @nogc nothrow
{
    version (AArch64)
        return (entry & 3) == 3;
    else version (RISCV64)
        return (entry & 0xf) == 1;
    else
        return (entry & 0x81) == 1;
}

private Result allocateTable(ref PhysicalAllocator allocator, out ulong table) @nogc nothrow
{
    auto result = allocator.allocate(1, table, pageSize, physicalLimit);
    if (result == Result.ok)
        (cast(ulong*) table)[0 .. 512] = 0;
    return result;
}

Result buildDirectMap(ref PhysicalAllocator allocator, const BootInfo* info, out ulong root,
        bool largeBlocks = true) @nogc nothrow
{
    if (!validBootInfo(info))
        return Result.invalid;
    version (LoongArch64) {} else
    {
        auto allocation = allocateTable(allocator, root);
        if (allocation != Result.ok)
            return allocation;
    }

    auto regions = cast(const(MemoryRegion)*) info.memoryMap;
    foreach (ref region; regions[0 .. info.memoryCount])
        if (region.kind == MemoryKind.conventional && region.length)
        {
            auto first = region.base == 0 ? pageSize : region.base;
            auto bytes = region.base == 0 ? region.length - pageSize : region.length;
            if (!bytes)
                continue;
            auto result = mapRange(allocator, root, first, bytes, largeBlocks);
            if (result != Result.ok)
                return result;
        }
    return mapRange(allocator, root, info.initrdBase, initrdAllocationBytes(info), largeBlocks);
}

void attachRamTables(ulong root, ulong sharedRoot) @nogc nothrow
{
    (cast(ulong*) root)[256 .. 512] = (cast(const(ulong)*) ramAddress(sharedRoot))[256 .. 512];
}

bool activateRamAliases(ref PhysicalAllocator allocator, out ulong highestPage) @nogc nothrow
{
    ramAliasesActive = true;
    foreach (ref extent; allocator.free[0 .. allocator.count])
    {
        auto last = extent.first + (extent.pages - 1) * pageSize;
        if (!probe(extent.first) || (last != extent.first && !probe(last)))
            return false;
        if (last > highestPage)
            highestPage = last;
    }
    return highestPage != 0;
}

private bool probe(ulong physical) @nogc nothrow
{
    auto location = cast(ulong*) ramAddress(physical);
    ulong saved = volatileLoad(location);
    ulong pattern = physical ^ 0x123456789abcdef0UL;
    volatileStore(location, pattern);
    bool matches = volatileLoad(location) == pattern;
    volatileStore(location, saved);
    return matches;
}
