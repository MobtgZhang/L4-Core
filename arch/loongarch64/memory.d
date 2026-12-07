module arch.loongarch64.memory;

import kernel.memory.virtual_ : MapFlags;
import core.volatile : volatileStore;

extern (C) void la_switch(ulong root) @nogc nothrow;

ulong encodeUserPage(ulong physical, uint flags) @nogc nothrow
{
    ulong descriptor;
    if (physical)
    {
        descriptor = physical | 0x1d; // V, PLV3, coherent cached memory.
        if (flags & MapFlags.write)
            descriptor |= 2;
        if (!(flags & MapFlags.execute))
            descriptor |= 1UL << 62;
    }
    return descriptor;
}

void updateUserPage(ulong root, ulong leaf, ulong index, ulong physical, uint flags) @nogc nothrow
{
    volatileStore(cast(ulong*) leaf + index, encodeUserPage(physical, flags));
    la_switch(root);
}
