module arch.io;

import core.volatile : volatileLoad, volatileStore;

// QEMU reference-board configuration access. Device policy and VirtIO register
// formats belong to drivers/; CPU IO instructions and board addresses stay here.
version (X86_64)
{
    extern (C) uint port_in32(ushort port) @nogc nothrow;
    extern (C) void port_out32(ushort port, uint value) @nogc nothrow;

    uint pciRead(uint functionId, uint offset) @nogc nothrow
    {
        port_out32(0xcf8, 0x80000000U | (functionId << 8) | (offset & 0xfc));
        return port_in32(0xcfc);
    }

    void pciWrite(uint functionId, uint offset, uint value) @nogc nothrow
    {
        port_out32(0xcf8, 0x80000000U | (functionId << 8) | (offset & 0xfc));
        port_out32(0xcfc, value);
    }
}
else
{
    version (AArch64)
        enum ulong ecamBase = 0x4010000000;
    else version (RISCV64)
        enum ulong ecamBase = 0x30000000;
    else version (LoongArch64)
        enum ulong ecamBase = 0x20000000;
    else
        static assert(false, "PCI access is not defined for this board");

    uint pciRead(uint functionId, uint offset) @nogc nothrow
    {
        return volatileLoad(cast(uint*)(ecamBase + (cast(ulong) functionId << 12) + offset));
    }

    void pciWrite(uint functionId, uint offset, uint value) @nogc nothrow
    {
        volatileStore(cast(uint*)(ecamBase + (cast(ulong) functionId << 12) + offset), value);
    }
}
