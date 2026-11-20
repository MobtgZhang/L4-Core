module arch.riscv64.memory;

import kernel.memory.virtual_ : MapFlags;
import core.volatile : volatileStore;

extern (C) void riscv_satp(ulong root) @nogc nothrow;

void updateUserPage(ulong root, ulong leaf, ulong index, ulong physical, uint flags) @nogc nothrow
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
    volatileStore(cast(ulong*) leaf + index, descriptor);
    riscv_satp(root); // SATP write plus SFENCE.VMA in the assembly backend.
}
