module kernel.memory.physical;
import abi.bootinfo;
import abi.native;

// Caller serializes changes (kernel big lock / single BSP during bootstrap).
struct PhysicalAllocator
{
    enum maxAllocations = 1024;
    enum maxExtents = 256 + maxAllocations;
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

    private Allocation[maxAllocations] allocated;
    private uint live;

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
        ulong pages = (end - first) / 4096;
        uint left = count, right = count;
        foreach (index, extent; free[0 .. count])
        {
            if (extent.first + extent.pages * 4096 == first)
                left = cast(uint) index;
            if (extent.first == end)
                right = cast(uint) index;
        }
        if (left < count)
        {
            free[left].pages += pages;
            if (right < count)
            {
                free[left].pages += free[right].pages;
                free[right] = free[--count];
            }
        }
        else if (right < count)
            free[right] = Extent(first, free[right].pages + pages);
        else
        {
            if (count + live == maxExtents)
                return Result.exhausted;
            free[count++] = Extent(first, pages);
        }
        available += pages;
        return Result.ok;
    }

    Result allocate(ulong pages, out ulong base, ulong alignment = 4096, ulong ceiling = ulong.max,
            ulong floor = 0) @nogc nothrow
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
            ulong candidate = e.first < floor ? floor : e.first;
            if (candidate > ulong.max - (alignment - 1))
                continue;
            ulong start = (candidate + alignment - 1) & ~(alignment - 1);
            ulong end = e.first + e.pages * 4096;
            if (start >= ceiling || bytes > ceiling - start || start > end || bytes > end - start)
                continue;
            ulong prefix = (start - e.first) / 4096, suffix = (end - start - bytes) / 4096;
            uint nextCount = count - 1 + cast(uint)(prefix != 0) + cast(uint)(suffix != 0);
            if (nextCount + live + 1 > maxExtents)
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
            ++live;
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
                a.pages = 0;
                --live;
                auto err = add(base, pages * 4096);
                if (err != Result.ok)
                {
                    a.pages = pages;
                    ++live;
                }
                return err;
            }
        return Result.stale;
    }

    bool owns(ulong base, ulong pages) const @nogc nothrow
    {
        if (pages)
            foreach (ref allocation; allocated)
                if (allocation.base == base && allocation.pages == pages)
                    return true;
        return false;
    }

    Result initialize(const BootInfo* b) @nogc nothrow
    {
        if (!validBootInfo(b))
            return Result.invalid;
        auto map = cast(const MemoryRegion*) b.memoryMap;
        for (uint i = 0; i < b.memoryCount; ++i)
            if (map[i].kind == MemoryKind.conventional)
            {
                auto err = add(map[i].base, map[i].length);
                if (err != Result.ok && err != Result.invalid)
                    return err;
            }
        return available ? Result.ok : Result.exhausted;
    }
}
