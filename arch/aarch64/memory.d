module arch.aarch64.memory;

import kernel.memory.virtual_ : MapFlags;
import core.volatile : volatileStore;

extern (C) void a64_switch(ulong root) @nogc nothrow;

ulong encodeUserPage(ulong physical, uint flags) @nogc nothrow
{
    ulong descriptor = physical | 3 | (1UL << 6) | (3UL << 8) | (1UL << 10) | (1UL << 53);
    if (!(flags & MapFlags.write))
        descriptor |= 1UL << 7;
    if (!(flags & MapFlags.execute))
        descriptor |= 1UL << 54;
    return descriptor;
}

void updateUserPage(ulong root, ulong leaf, ulong index, ulong physical, uint flags) @nogc nothrow
{
    // Break-before-make is required when changing a valid descriptor's attributes.
    volatileStore(cast(ulong*) leaf + index, 0UL);
    a64_switch(root);
    if (physical)
    {
        volatileStore(cast(ulong*) leaf + index, encodeUserPage(physical, flags));
        a64_switch(root);
    }
}
