module abi.platform;
// Stable wire identifiers; target selection belongs to arch.target.
enum Architecture : uint
{
    x86_64 = 1,
    aarch64,
    riscv64,
    loongarch64
}
