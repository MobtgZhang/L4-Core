module kernel.memory.space;

import abi.native;
import kernel.memory.physical;
import kernel.memory.virtual_;

/// The backend updates one existing leaf table, then synchronizes the local TLB.
/// A zero physical address removes the entry. The caller validates all arguments.
alias UpdatePage = void function(ulong root, ulong leaf, ulong index,
        ulong physical, uint flags) @nogc nothrow;

/** Per-process ownership and demand paging, independent of CPU page formats.
 *
 * Mutations are serialized by the boot CPU's exception boundary. Each process
 * owns at most 64 dynamic pages in its preallocated 2 MiB user aperture. Static
 * image/stack mappings are tracked for checked copies but cannot be released by
 * an untrusted process. No user pointer is ever dereferenced in supervisor mode.
 */
struct UserMemory
{
    private struct Region
    {
        ulong address, pages;
        uint flags;
    }

    private struct OwnedPage
    {
        ulong address, physical;
    }

    private PhysicalAllocator* allocator;
    private UpdatePage update;
    private ulong root, leaf, heap, ceiling;
    private Region[16] regions;
    private OwnedPage[64] owned;
    private AddressSpace mappings;
    uint faults;

    void initialize(PhysicalAllocator* allocator, UpdatePage update, ulong root,
            ulong leaf, ulong heap, ulong ceiling) @nogc nothrow
    {
        this = UserMemory.init;
        this.allocator = allocator;
        this.update = update;
        this.root = root;
        this.leaf = leaf;
        this.heap = heap;
        this.ceiling = ceiling;
    }

    Result track(ulong address, ulong physical, ulong pages, uint flags) @nogc nothrow
    {
        return mappings.map(address, physical, pages, flags | MapFlags.user);
    }

    static bool validFlags(uint flags) @nogc nothrow
    {
        return (flags & MapFlags.read) != 0
            && (flags & ~(MapFlags.read | MapFlags.write | MapFlags.execute)) == 0
            && (flags & (MapFlags.write | MapFlags.execute)) != (MapFlags.write | MapFlags.execute);
    }

    /// Reserve virtual space. Physical pages are committed on first access.
    Result reserve(ulong pages, uint flags, out ulong address) @nogc nothrow
    {
        address = 0;
        if (allocator is null || update is null || !pages || pages > owned.length
                || (heap & 4095) || heap > ulong.max - owned.length * 4096
                || (heap & ~0x1fffffUL) != ((heap + owned.length * 4096 - 1) & ~0x1fffffUL))
            return Result.invalid;
        if (!validFlags(flags) || (flags & MapFlags.execute))
            return Result.denied;
        size_t slot = regions.length;
        ulong reserved;
        foreach (i, region; regions)
        {
            reserved += region.pages;
            if (!region.pages)
                slot = i;
        }
        if (slot == regions.length || reserved + pages > owned.length)
            return Result.exhausted;
        // First-fit over the bounded aperture, including holes from released regions.
        for (ulong candidate = heap; candidate + pages * 4096 <= heap + owned.length * 4096; candidate += 4096)
        {
            bool overlap;
            foreach (region; regions)
                if (region.pages && candidate < region.address + region.pages * 4096
                        && region.address < candidate + pages * 4096)
                    overlap = true;
            if (!overlap)
            {
                regions[slot] = Region(candidate, pages, flags);
                address = candidate;
                return Result.ok;
            }
        }
        return Result.exhausted;
    }

    /// Resolve only authorized translation faults. Permission faults stay faults.
    Result fault(ulong address, uint access) @nogc nothrow
    {
        if (!access || (access & ~7U))
            return Result.invalid;
        ulong physical;
        auto known = mappings.translate(address, access | MapFlags.user, physical);
        if (known != Result.notFound)
            return known;
        foreach (region; regions)
        {
            if (!region.pages || address < region.address || address - region.address >= region.pages * 4096)
                continue;
            if ((region.flags & access) != access)
                return Result.denied;
            foreach (ref page; owned)
                if (!page.physical)
                {
                    auto result = allocator.allocate(1, physical, 4096, ceiling);
                    if (result != Result.ok)
                        return result;
                    (cast(ubyte*) physical)[0 .. 4096] = 0;
                    ulong aligned = address & ~4095UL;
                    result = mappings.map(aligned, physical, 1, region.flags | MapFlags.user);
                    if (result != Result.ok)
                    {
                        allocator.release(physical, 1);
                        return result;
                    }
                    update(root, leaf, (aligned >> 12) & 511, physical, region.flags);
                    page = OwnedPage(aligned, physical);
                    ++faults;
                    return Result.ok;
                }
            return Result.exhausted;
        }
        return Result.notFound;
    }

    /// Validate every page before any external IO or copy can change state.
    Result validate(ulong address, ulong bytes, uint access) @nogc nothrow
    {
        if (address > ulong.max - bytes || !access || (access & ~7U))
            return Result.invalid;
        ulong done;
        while (done < bytes)
        {
            ulong physical;
            auto result = mappings.translate(address + done, access | MapFlags.user, physical);
            if (result == Result.notFound)
                result = fault(address + done, access);
            if (result != Result.ok)
                return result == Result.notFound ? Result.denied : result;
            ulong chunk = 4096 - ((address + done) & 4095);
            done += chunk < bytes - done ? chunk : bytes - done;
        }
        return Result.ok;
    }

    Result copyIn(ulong source, ubyte[] output) @nogc nothrow
    {
        auto result = validate(source, output.length, MapFlags.read);
        if (result != Result.ok)
            return result;
        size_t done;
        while (done < output.length)
        {
            ulong physical;
            mappings.translate(source + done, MapFlags.read | MapFlags.user, physical);
            size_t chunk = cast(size_t)(4096 - ((source + done) & 4095));
            if (chunk > output.length - done)
                chunk = output.length - done;
            foreach (i; 0 .. chunk)
                output[done + i] = (cast(const(ubyte)*) physical)[i];
            done += chunk;
        }
        return Result.ok;
    }

    Result copyOut(ulong destination, const(ubyte)[] input) @nogc nothrow
    {
        auto result = validate(destination, input.length, MapFlags.write);
        if (result != Result.ok)
            return result;
        size_t done;
        while (done < input.length)
        {
            ulong physical;
            mappings.translate(destination + done, MapFlags.write | MapFlags.user, physical);
            size_t chunk = cast(size_t)(4096 - ((destination + done) & 4095));
            if (chunk > input.length - done)
                chunk = input.length - done;
            foreach (i; 0 .. chunk)
                (cast(ubyte*) physical)[i] = input[done + i];
            done += chunk;
        }
        return Result.ok;
    }

    Result protect(ulong address, uint flags) @nogc nothrow
    {
        if (!validFlags(flags) || (flags & MapFlags.execute))
            return Result.denied;
        foreach (ref region; regions)
            if (region.pages && region.address == address)
            {
                // Executable anonymous pages are deliberately disallowed. This
                // also prevents writing code, then laundering it through RX.
                if (flags & MapFlags.execute)
                    return Result.denied;
                foreach (page; owned)
                    if (page.physical && page.address >= address && page.address - address < region.pages * 4096)
                    {
                        update(root, leaf, (page.address >> 12) & 511, page.physical, flags);
                        mappings.protect(page.address, flags | MapFlags.user);
                    }
                region.flags = flags;
                return Result.ok;
            }
        return Result.notFound;
    }

    Result release(ulong address) @nogc nothrow
    {
        foreach (ref region; regions)
            if (region.pages && region.address == address)
            {
                foreach (ref page; owned)
                    if (page.physical && page.address >= address && page.address - address < region.pages * 4096)
                    {
                        // Remove access and invalidate TLBs before returning a
                        // frame to the allocator for use by another process.
                        update(root, leaf, (page.address >> 12) & 511, 0, 0);
                        mappings.unmap(page.address);
                        if (allocator.release(page.physical, 1) != Result.ok)
                            return Result.io;
                        page = OwnedPage.init;
                    }
                region = Region.init;
                return Result.ok;
            }
        return Result.notFound;
    }

    void clear() @nogc nothrow
    {
        foreach (region; regions)
            if (region.pages)
                release(region.address);
    }
}
