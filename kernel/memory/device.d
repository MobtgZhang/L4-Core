module kernel.memory.device;

import abi.native;

struct MmioWindow
{
    ulong base, bytes;
}

/// Drivers publish physical MMIO windows before address-space construction.
/// Architecture code decides descriptor sizes and memory attributes. Clients
/// never receive direct access to these supervisor-only mappings.
__gshared MmioWindow[16] deviceWindows;
__gshared uint deviceWindowCount;

Result retainDeviceWindow(ulong base, ulong bytes) @nogc nothrow
{
    if (!base || !bytes || base > ulong.max - bytes)
        return Result.invalid;
    foreach (window; deviceWindows[0 .. deviceWindowCount])
        if (base >= window.base && base - window.base <= window.bytes
                && bytes <= window.bytes - (base - window.base))
            return Result.ok;
    if (deviceWindowCount == deviceWindows.length)
        return Result.exhausted;
    deviceWindows[deviceWindowCount++] = MmioWindow(base, bytes);
    return Result.ok;
}
