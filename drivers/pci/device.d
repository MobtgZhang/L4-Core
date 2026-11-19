module drivers.pci.device;

import abi.native;
import arch.io : pciRead, pciWrite;

struct PciDevice
{
    uint functionId;

    uint read(uint offset) const @nogc nothrow
    {
        return pciRead(functionId, offset);
    }

    ulong memoryBar(uint index) const @nogc nothrow
    {
        if (index >= 6)
            return 0;
        uint low = read(0x10 + index * 4);
        if ((low & 1) != 0 || low == 0)
            return 0;
        ulong address = low & ~15U;
        if ((low & 6) == 4)
        {
            if (index == 5)
                return 0;
            address |= cast(ulong) read(0x14 + index * 4) << 32;
        }
        return address;
    }

    void enableDma() const @nogc nothrow
    {
        // Write only Command; Status is W1C and must not be echoed back.
        pciWrite(functionId, 4, (read(4) & 0xffff) | 6);
    }
}

/// Enumerate the QEMU root bus. Bridge traversal is a separate platform extension.
Result findVirtioBlock(uint ordinal, out PciDevice device) @nogc nothrow
{
    device = PciDevice.init;
    uint found;
    foreach (functionId; 0 .. 256U)
    {
        uint identity = pciRead(functionId, 0);
        uint vendor = identity & 0xffff;
        uint product = identity >> 16;
        if (vendor == 0x1af4 && (product == 0x1042 || product == 0x1001))
        {
            if (found++ == ordinal)
            {
                device.functionId = functionId;
                return Result.ok;
            }
        }
    }
    return Result.notFound;
}
