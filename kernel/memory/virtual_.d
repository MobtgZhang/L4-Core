module kernel.memory.virtual_;
import abi.native;
import arch.target : userAddressLimit;

enum MapFlags : uint
{
    read = 1,
    write = 2,
    execute = 4,
    user = 8,
    device = 16
}

struct Mapping
{
    ulong va, pa, pages;
    uint flags;
}
// Authorization and range policy, separate from each architecture's hardware page tables.
struct AddressSpace
{
    Mapping[128] entries;
    uint count;
    static bool range(ulong start, ulong pages) @nogc nothrow
    {
        return pages && pages <= ulong.max / 4096 && !(start & 4095) && start <= ulong.max - pages * 4096;
    }

    Result map(ulong va, ulong pa, ulong pages, uint flags) @nogc nothrow
    {
        if (!range(va, pages) || !range(pa, pages) || !(flags & MapFlags.read) || (flags & ~31U))
            return Result.invalid;
        if ((flags & (MapFlags.write | MapFlags.execute)) == (MapFlags.write | MapFlags.execute))
            return Result.denied;
        if ((flags & MapFlags.user) && (va < 4096 || va >= userAddressLimit || pages * 4096 > userAddressLimit - va))
            return Result.denied;
        foreach (ref e; entries[0 .. count])
            if (va < e.va + e.pages * 4096 && e.va < va + pages * 4096)
                return Result.busy;
        if (count == entries.length)
            return Result.exhausted;
        entries[count++] = Mapping(va, pa, pages, flags);
        return Result.ok;
    }

    Result unmap(ulong va) @nogc nothrow
    {
        for (uint i; i < count; ++i)
            if (entries[i].va == va)
            {
                entries[i] = entries[--count];
                return Result.ok;
            }
        return Result.notFound;
    }

    Result protect(ulong va, uint flags) @nogc nothrow
    {
        if (!(flags & MapFlags.read) || (flags & ~31U))
            return Result.invalid;
        if ((flags & (MapFlags.write | MapFlags.execute)) == (MapFlags.write | MapFlags.execute))
            return Result.denied;
        foreach (ref entry; entries[0 .. count])
            if (entry.va == va)
            {
                if ((flags & MapFlags.user) && !(entry.flags & MapFlags.user))
                    return Result.denied;
                entry.flags = flags;
                return Result.ok;
            }
        return Result.notFound;
    }

    Result translate(ulong va, uint access, out ulong pa) const @nogc nothrow
    {
        pa = 0;
        if (!access || (access & ~31U))
            return Result.invalid;
        foreach (ref e; entries[0 .. count])
            if (va >= e.va && va - e.va < e.pages * 4096)
            {
                if ((e.flags & access) != access)
                    return Result.denied;
                pa = e.pa + va - e.va;
                return Result.ok;
            }
        return Result.notFound;
    }
}
