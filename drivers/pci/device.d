module drivers.pci.device;

import abi.native;
import arch.io : pciRead, pciWrite;

struct PciDevice
{
    enum uint memorySpace = 1U << 1, busMaster = 1U << 2, disableIntx = 1U << 10;

    uint functionId;

    uint read(uint offset) const @nogc nothrow
    {
        return pciRead(functionId, offset);
    }

    void write(uint offset, uint value) const @nogc nothrow
    {
        pciWrite(functionId, offset, value);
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

    uint command() const @nogc nothrow
    {
        return read(4) & 0xffff;
    }

    void setCommand(uint value) const @nogc nothrow
    {
        pciWrite(functionId, 4, value & 0xffff);
    }
}

Result findVirtioBlock(uint ordinal, out PciDevice device) @nogc nothrow
{
    device = PciDevice.init;
    ubyte[256] buses, limits;
    bool[256] visited;
    visited[0] = true;
    limits[0] = 255;
    uint queued = 1;
    for (uint busIndex = 0; busIndex < queued; ++busIndex)
    {
        uint bus = buses[busIndex];
        for (uint slot = 0; slot < 32; ++slot)
        {
            uint firstFunction = (bus << 8) | (slot << 3);
            uint functionCount = 1;
            for (uint functionIndex = 0; functionIndex < functionCount; ++functionIndex)
            {
                uint functionId = firstFunction + functionIndex;
                uint identity = pciRead(functionId, 0);
                if ((identity & 0xffff) == 0xffff)
                    continue;
                uint header = (pciRead(functionId, 0x0c) >> 16) & 0xff;
                if (!functionIndex && (header & 0x80))
                    functionCount = 8;
                if (identity == 0x10421af4 || identity == 0x10011af4)
                {
                    if (!ordinal)
                    {
                        device.functionId = functionId;
                        return Result.ok;
                    }
                    --ordinal;
                }
                if ((header & 0x7f) != 1)
                    continue;
                uint numbering = pciRead(functionId, 0x18);
                uint primary = numbering & 0xff;
                uint secondary = (numbering >> 8) & 0xff;
                uint subordinate = (numbering >> 16) & 0xff;
                if (primary != bus || secondary <= bus || secondary > subordinate
                        || subordinate > limits[busIndex] || visited[secondary])
                    continue;
                visited[secondary] = true;
                buses[queued] = cast(ubyte) secondary;
                limits[queued++] = cast(ubyte) subordinate;
            }
        }
    }
    return Result.notFound;
}
