module drivers.virtio.queue;
import abi.native;
import core.atomic : atomicFence, MemoryOrder;

// Split virtqueue memory layout; caller provides DMA-safe, identity-addressed memory.
struct Descriptor
{
    ulong address;
    uint length;
    ushort flags, next;
}

struct UsedElement
{
    uint id, length;
}

static assert(Descriptor.sizeof == 16);
struct Virtqueue
{
    Descriptor* descriptors;
    ushort* available;
    ushort* used;
    ushort size, consumed;
    bool[256] outstanding;
    Result initialize(void* memory, size_t bytes, ushort count) @nogc nothrow
    {
        if (memory is null || (cast(size_t) memory & 4095) || !count || count > 256 || (count & (count - 1)))
            return Result.invalid;
        size_t usedOffset = ((count * 16 + 6 + count * 2) + 4095) & ~4095;
        if (bytes < usedOffset + 6 + count * 8)
            return Result.exhausted;
        (cast(ubyte*) memory)[0 .. bytes] = 0;
        descriptors = cast(Descriptor*) memory;
        available = cast(ushort*)(cast(ubyte*) memory + count * 16);
        used = cast(ushort*)(cast(ubyte*) memory + usedOffset);
        size = count;
        consumed = 0;
        outstanding[] = false;
        return Result.ok;
    }

    Result submit(ulong address, uint bytes, bool deviceWrites, out ushort id) @nogc nothrow
    {
        id = 0;
        if (!size || !bytes || address > ulong.max - bytes)
            return Result.invalid;
        while (id < size && outstanding[id])
            ++id;
        if (id == size)
            return Result.exhausted;
        outstanding[id] = true;
        descriptors[id] = Descriptor(address, bytes, cast(ushort)(deviceWrites ? 2 : 0), 0);
        available[2 + available[1] % size] = id;
        atomicFence!(MemoryOrder.rel)();
        ++available[1];
        return Result.ok;
    }

    Result complete(out ushort id, out uint bytes) @nogc nothrow
    {
        id = 0;
        bytes = 0;
        if (!size)
            return Result.invalid;
        // DMA producer; volatile read keeps the device-owned index observable.
        import core.volatile : volatileLoad;

        ushort index = volatileLoad(used + 1);
        atomicFence!(MemoryOrder.acq)();
        if (index == consumed)
            return Result.wouldBlock;
        if (cast(ushort)(index - consumed) > size)
            return Result.io;
        auto address = cast(UsedElement*)(used + 2) + consumed % size;
        UsedElement element;
        element.id = volatileLoad(&address.id);
        element.length = volatileLoad(&address.length);
        if (element.id >= size || !outstanding[element.id] || element.length > descriptors[element.id].length)
            return Result.io;
        id = cast(ushort) element.id;
        bytes = element.length;
        outstanding[id] = false;
        ++consumed;
        return Result.ok;
    }
}
