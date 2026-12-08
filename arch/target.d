module arch.target;
import abi.platform;

version (X86_64)
{
    enum architecture = Architecture.x86_64;
    enum machineName = "x86_64";
    enum ushort elfMachine = 62;
    enum ulong userAddressLimit = 1UL << 47;
    enum ulong isolationProbe = 0x02000000;
    enum ulong bootstrapUserBase = 0x40000000;
    enum ulong bootstrapRamCeiling = 0x40000000;
}
else version (AArch64)
{
    enum architecture = Architecture.aarch64;
    enum machineName = "aarch64";
    enum ushort elfMachine = 183;
    enum ulong userAddressLimit = 1UL << 38;
    enum ulong isolationProbe = 0x48000000;
    enum ulong bootstrapUserBase = 0x100000000;
    enum ulong bootstrapRamCeiling = 0x80000000;
}
else version (RISCV64)
{
    enum architecture = Architecture.riscv64;
    enum machineName = "riscv64";
    enum ushort elfMachine = 243;
    enum ulong userAddressLimit = 1UL << 47;
    enum ulong isolationProbe = 0x88000000;
    enum ulong bootstrapUserBase = 0x100000000;
    enum ulong bootstrapRamCeiling = 0xc0000000;
}
else version (LoongArch64)
{
    enum architecture = Architecture.loongarch64;
    enum machineName = "loongarch64";
    enum ushort elfMachine = 258;
    enum ulong userAddressLimit = 1UL << 47;
    enum ulong isolationProbe = 0x02000000;
    enum ulong bootstrapUserBase = 0x40000000;
    enum ulong bootstrapRamCeiling = ulong.max;
}
else
    static assert(false, "Unsupported CPU");
