module arch.riscv64.memory;

import kernel.memory.virtual_ : MapFlags;
import core.volatile : volatileStore;

extern (C) void riscv_satp(ulong root) @nogc nothrow;

ulong encodeUserPage(ulong physical, uint flags) @nogc nothrow
{
    ulong descriptor;
    if (physical)
    {
        descriptor = ((physical >> 12) << 10) | 0xd3; // V, R, U, A, D.
        if (flags & MapFlags.write)
            descriptor |= 4;
        if (flags & MapFlags.execute)
            descriptor |= 8;
    }
    return descriptor;
}

void updateUserPage(ulong root, ulong leaf, ulong index, ulong physical, uint flags) @nogc nothrow
{
    volatileStore(cast(ulong*) leaf + index, encodeUserPage(physical, flags));
    riscv_satp(root); // SATP write plus SFENCE.VMA in the assembly backend.
}
