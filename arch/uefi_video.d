module arch.uefi_video;

import abi.native;
import boot.uefi.protocol;

/// Keep firmware-specific display workarounds out of the portable menu.
Result prepareFirmwareVideo(SystemTable* system) @nogc nothrow
{
    version (AArch64)
    {
        import arch.aarch64.uefi_video : installVgaGop;

        Graphics* existing;
        auto guid = gopGuid;
        if (call(system.boot.f[BootService.locateProtocol], cast(ulong)&guid, 0, cast(ulong)&existing) == success)
            return Result.ok;
        return installVgaGop(system);
    }
    else
        return Result.ok;
}
