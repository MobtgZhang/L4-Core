module arch.aarch64.memory;

import kernel.memory.virtual_ : MapFlags;
import core.volatile : volatileStore;

extern (C) void a64_switch(ulong root) @nogc nothrow;

void updateUserPage(ulong root, ulong leaf, ulong index, ulong physical, uint flags) @nogc nothrow
{
    // Break-before-make is required when changing a valid descriptor's attributes.
    volatileStore(cast(ulong*) leaf + index, 0UL);
    a64_switch(root);
    if (physical)
    {
        ulong descriptor = physical | 3 | (1UL << 6) | (3UL << 8) | (1UL << 10) | (1UL << 53);
        if (!(flags & MapFlags.write))
            descriptor |= 1UL << 7;
        if (!(flags & MapFlags.execute))
            descriptor |= 1UL << 54;
        volatileStore(cast(ulong*) leaf + index, descriptor);
        a64_switch(root);
    }
}
