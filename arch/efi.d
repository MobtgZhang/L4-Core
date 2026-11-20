module arch.efi;
import abi.bootinfo;

// UEFI x86-64 uses Microsoft x64; other targets use the platform C ABI.
version (X86_64)
{
    extern (C) ulong efi_call(void* function_, ulong a, ulong b, ulong c, ulong d, ulong e) @nogc nothrow;
    ulong call(void* f, ulong a = 0, ulong b = 0, ulong c = 0, ulong d = 0, ulong e = 0) @nogc nothrow
    {
        return efi_call(f, a, b, c, d, e);
    }
}
else
{
    alias Function = extern (C) ulong function(ulong, ulong, ulong, ulong, ulong) @nogc nothrow;
    ulong call(void* f, ulong a = 0, ulong b = 0, ulong c = 0, ulong d = 0, ulong e = 0) @nogc nothrow
    {
        return (cast(Function) f)(a, b, c, d, e);
    }
}

// Allocate architecture-owned handoff resources before the final firmware map.
ulong prepareHandoff(void* allocatePages, BootInfo* info, void* locateProtocol) @nogc nothrow
{
    version (X86_64)
    {
        ulong lowPage = 0xfffff;
        auto status = call(allocatePages, 1, 2, 1, cast(ulong)&lowPage);
        if (status)
            return status;
        info.apTrampoline = lowPage;
    }
    else version (RISCV64)
    {
        import boot.uefi.protocol : Guid, unsupported;

        // OpenSBI may choose any hart to boot UEFI. Read the mandatory RISC-V
        // boot protocol rather than treating hart 0 as the current processor.
        // Layout: edk2 UefiCpuPkg/Include/Protocol/RiscVBootProtocol.h.
        struct RiscvBootProtocol
        {
            ulong revision;
            void* getBootHartId;
        }
        auto guid = Guid(0xccd15fec, 0x6f73, 0x4eec,
                [0x83, 0x95, 0x3e, 0x69, 0xe4, 0xb9, 0x40, 0xbf]);
        RiscvBootProtocol* protocol;
        auto status = call(locateProtocol, cast(ulong) &guid, 0, cast(ulong) &protocol);
        if (status)
            return status;
        if (protocol is null || protocol.revision < 0x10000 || protocol.getBootHartId is null)
            return unsupported;
        return call(protocol.getBootHartId, cast(ulong) protocol, cast(ulong) &info.bootCpu);
    }
    return 0;
}
