module arch.x86_64.memory;

import kernel.memory.virtual_ : MapFlags;
import core.volatile : volatileStore;

ulong encodeUserPage(ulong physical, uint flags) @nogc nothrow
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
    return descriptor;
}

void updateUserPage(ulong root, ulong leaf, ulong index, ulong physical, uint flags) @nogc nothrow
{
    volatileStore(cast(ulong*) leaf + index, encodeUserPage(physical, flags));
}
