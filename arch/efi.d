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
ulong prepareHandoff(void* allocatePages, BootInfo* info) @nogc nothrow
{
    version (X86_64)
    {
        ulong lowPage = 0xfffff;
        auto status = call(allocatePages, 1, 2, 1, cast(ulong)&lowPage);
        if (status)
            return status;
        info.apTrampoline = lowPage;
    }
    return 0;
}
