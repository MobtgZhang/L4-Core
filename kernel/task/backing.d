module kernel.task.backing;

import abi.native : Result;
import kernel.memory.physical : PhysicalAllocator;

struct ContextFrames
{
    private PhysicalAllocator.Allocation[128] allocations;
    private size_t count;

    Result allocate(ref PhysicalAllocator allocator, ulong pages, ulong ceiling,
            out ulong address) @nogc nothrow
    {
        if (count == allocations.length)
            return Result.exhausted;
        auto result = allocator.allocate(pages, address, 4096, ceiling);
        if (result == Result.ok)
        {
            allocations[count++] = PhysicalAllocator.Allocation(address, pages);
            (cast(ubyte*) address)[0 .. pages * 4096] = 0;
        }
        return result;
    }

    Result release(ref PhysicalAllocator allocator) @nogc nothrow
    {
        while (count)
        {
            auto allocation = allocations[count - 1];
            auto result = allocator.release(allocation.base, allocation.pages);
            if (result != Result.ok)
                return result;
            --count;
        }
        return Result.ok;
    }
}
