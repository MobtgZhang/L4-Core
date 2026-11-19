module kernel.memory.physical;
import abi.bootinfo;
import abi.native;

// Bounded allocator: only conventional UEFI pages; all boot allocations remain reserved.
// Caller serializes changes (kernel big lock / single BSP during bootstrap).
struct PhysicalAllocator
{
    enum maxExtents = 256;
    struct Extent
    {
        ulong first, pages;
    }

    Extent[maxExtents] free;
    uint count;
    ulong available;
    struct Allocation
    {
        ulong base, pages;
    }

    Allocation[1024] allocated;

    Result add(ulong base, ulong bytes) @nogc nothrow
    {
        if (bytes == 0 || base > ulong.max - bytes || base > ulong.max - 4095)
            return Result.invalid;
        ulong first = (base + 4095) & ~4095UL;
        ulong end = (base + bytes) & ~4095UL;
        if (first == 0)
            first = 4096;
        if (end <= first)
            return Result.invalid;
        foreach (ref a; allocated)
            if (a.pages && first < a.base + a.pages * 4096 && a.base < end)
                return Result.busy;
        foreach (ref e; free[0 .. count])
            if (first < e.first + e.pages * 4096 && e.first < end)
                return Result.invalid;
        if (count == maxExtents)
            return Result.exhausted;
        free[count++] = Extent(first, (end - first) / 4096);
        available += (end - first) / 4096;
        coalesce();
        return Result.ok;
    }

    void coalesce() @nogc nothrow
    {
        for (uint i = 0; i < count; ++i)
            for (uint j = i + 1; j < count; ++j)
                if (free[j].first < free[i].first)
                {
                    auto t = free[i];
                    free[i] = free[j];
                    free[j] = t;
                }
        for (uint i = 0; i + 1 < count;)
        {
            if (free[i].first + free[i].pages * 4096 == free[i + 1].first)
            {
                free[i].pages += free[i + 1].pages;
                for (uint j = i + 1; j + 1 < count; ++j)
                    free[j] = free[j + 1];
                --count;
            }
            else
                ++i;
        }
    }

    Result allocate(ulong pages, out ulong base, ulong alignment = 4096, ulong ceiling = ulong.max) @nogc nothrow
    {
        base = 0;
        if (!pages || pages > ulong.max / 4096 || alignment < 4096 || (alignment & (alignment - 1)))
            return Result.invalid;
        uint slot;
        while (slot < allocated.length && allocated[slot].pages)
            ++slot;
        if (slot == allocated.length)
            return Result.exhausted;
        ulong bytes = pages * 4096;
        for (uint i = 0; i < count; ++i)
        {
            auto e = free[i];
            if (e.first > ulong.max - (alignment - 1))
                continue;
            ulong start = (e.first + alignment - 1) & ~(alignment - 1);
            ulong end = e.first + e.pages * 4096;
            if (start >= ceiling || bytes > ceiling - start || start > end || bytes > end - start)
                continue;
            ulong prefix = (start - e.first) / 4096, suffix = (end - start - bytes) / 4096;
            if (prefix && suffix && count == maxExtents)
                continue;
            if (prefix)
            {
                free[i].pages = prefix;
                if (suffix)
                    free[count++] = Extent(start + bytes, suffix);
            }
            else if (suffix)
                free[i] = Extent(start + bytes, suffix);
            else
            {
                free[i] = free[--count];
            }
            allocated[slot] = Allocation(start, pages);
            available -= pages;
            base = start;
            return Result.ok;
        }
        return Result.exhausted;
    }

    Result release(ulong base, ulong pages) @nogc nothrow
    {
        if (!base || base % 4096 || !pages || pages > ulong.max / 4096)
            return Result.invalid;
        foreach (ref a; allocated)
            if (a.base == base && a.pages == pages)
            {
                // add() may fail without changing state; restore the ownership record on failure.
                a.pages = 0;
                auto err = add(base, pages * 4096);
                if (err != Result.ok)
                    a.pages = pages;
                return err;
            }
        return Result.stale;
    }

    Result initialize(const BootInfo* b) @nogc nothrow
    {
        if (!validBootInfo(b))
            return Result.invalid;
        auto map = cast(const MemoryRegion*) b.memoryMap;
        for (uint i = 0; i < b.memoryCount; ++i)
            if (map[i].kind == 7)
            {
                auto err = add(map[i].base, map[i].length);
                if (err != Result.ok && err != Result.invalid)
                    return err;
            }
        return available ? Result.ok : Result.exhausted;
    }
}
