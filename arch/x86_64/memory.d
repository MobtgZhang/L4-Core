module arch.x86_64.memory;

import kernel.memory.virtual_ : MapFlags;
import core.volatile : volatileStore;

extern (C) void load_cr3(ulong root) @nogc nothrow;

void updateUserPage(ulong root, ulong leaf, ulong index, ulong physical, uint flags) @nogc nothrow
{
    ulong descriptor;
    if (physical)
    {
        descriptor = physical | 5; // Present, user; write is an explicit grant.
        if (flags & MapFlags.write)
            descriptor |= 2;
        if (!(flags & MapFlags.execute))
            descriptor |= 1UL << 63;
    }
    volatileStore(cast(ulong*) leaf + index, descriptor);
    load_cr3(root);
}
