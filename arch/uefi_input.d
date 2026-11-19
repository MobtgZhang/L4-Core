module arch.uefi_input;

import boot.uefi.protocol;

/// Prefer the firmware console; board-specific fallbacks stay below arch/.
Status readFirmwareKey(SystemTable* system, out Key key) @nogc nothrow
{
    auto status = call(system.input.read, cast(ulong) system.input, cast(ulong)&key);
    version (LoongArch64)
    {
        if (status == notReady)
        {
            import arch.loongarch64.uefi_input : pollSerialKey;
            return pollSerialKey(key);
        }
    }
    return status;
}
