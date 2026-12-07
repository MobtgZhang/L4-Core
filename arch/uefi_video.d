module arch.uefi_video;

import boot.uefi.protocol;

/// Keep firmware-specific display workarounds out of the portable menu.
Graphics* findFirmwareVideo(SystemTable* system) @nogc nothrow
{
    Graphics* existing;
    auto guid = gopGuid;
    if (call(system.boot.f[BootService.locateProtocol], cast(ulong)&guid, 0, cast(ulong)&existing) == success
            && existing !is null)
        return existing;
    version (AArch64)
    {
        import arch.aarch64.uefi_video : createVgaGop;

        return createVgaGop(system);
    }
    else
        return null;
}
