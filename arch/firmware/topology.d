module arch.firmware.topology;
import abi.native;
import abi.bootinfo;
import kernel.smp.manager;

@nogc nothrow:
private uint le32(const(ubyte)* p)
{
    return cast(uint) p[0] | cast(uint) p[1] << 8 | cast(uint) p[2] << 16 | cast(uint) p[3] << 24;
}

private ulong le64(const(ubyte)* p)
{
    return le32(p) | cast(ulong) le32(p + 4) << 32;
}

private uint be32(const(ubyte)* p)
{
    return cast(uint) p[3] | cast(uint) p[2] << 8 | cast(uint) p[1] << 16 | cast(uint) p[0] << 24;
}

private bool checksum(const(ubyte)* p, uint bytes)
{
    ubyte sum;
    foreach (i; 0 .. bytes)
        sum += p[i];
    return sum == 0;
}

private bool table(const(ubyte)* p)
{
    return p !is null && le32(p + 4) >= 36 && le32(p + 4) <= 1024 * 1024 && checksum(p, le32(p + 4));
}

Result acpiTopology(ulong rsdpAddress, ref SmpManager manager)
{
    if (!rsdpAddress)
        return Result.notFound;
    auto r = cast(const(ubyte)*) rsdpAddress;
    if (r[0 .. 8] != cast(const(ubyte)[]) "RSD PTR " || !checksum(r, 20))
        return Result.invalid;
    bool xsdt = r[15] >= 2;
    if (xsdt && (le32(r + 20) < 36 || le32(r + 20) > 4096 || !checksum(r, le32(r + 20))))
        return Result.invalid;
    auto root = cast(const(ubyte)*)(xsdt ? le64(r + 24) : le32(r + 16));
    if (!table(root))
        return Result.invalid;
    auto step = xsdt ? 8 : 4;
    for (uint offset = 36; offset + step <= le32(root + 4); offset += step)
    {
        auto child = cast(const(ubyte)*)(xsdt ? le64(root + offset) : le32(root + offset));
        if (!table(child) || child[0 .. 4] != cast(const(ubyte)[]) "APIC")
            continue;
        uint length = le32(child + 4);
        if (length < 44)
            return Result.invalid;
        for (uint p = 44; p < length;)
        {
            if (length - p < 2 || child[p + 1] < 2 || child[p + 1] > length - p)
                return Result.invalid;
            uint type = child[p], size = child[p + 1];
            ulong id;
            bool enabled;
            if (type == 0 && size >= 8)
            {
                id = child[p + 3];
                enabled = (le32(child + p + 4) & 1) != 0;
            }
            else if (type == 9 && size >= 16)
            {
                id = le32(child + p + 4);
                enabled = (le32(child + p + 8) & 1) != 0;
            }
            else if (type == 11 && size >= 80)
            {
                id = le64(child + p + 68);
                enabled = (le32(child + p + 12) & 1) != 0;
            }
            else if (type == 24 && size >= 36)
            {
                id = le64(child + p + 8);
                enabled = (le32(child + p + 4) & 1) != 0;
            }
            else if (type == 17 && size >= 15)
            {
                id = le32(child + p + 7);
                enabled = (le32(child + p + 11) & 1) != 0;
            }
            if (enabled)
            {
                auto result = manager.discover(id);
                if (result != Result.ok && result != Result.busy)
                    return result;
            }
            p += size;
        }
        return Result.ok;
    }
    return Result.notFound;
}

Result fdtTopology(ulong address, ref SmpManager manager)
{
    if (!address)
        return Result.notFound;
    auto f = cast(const(ubyte)*) address;
    if (be32(f) != 0xd00dfeed)
        return Result.invalid;
    uint size = be32(f + 4), structures = be32(f + 8), strings = be32(f + 12), stringBytes = be32(f + 32), structureBytes = be32(
            f + 36);
    if (size < 40 || size > 16 * 1024 * 1024 || structures > size || strings > size || stringBytes > size - strings || structureBytes > size - structures)
        return Result.invalid;
    uint p = structures, end = structures + structureBytes, depth, cpuDepth;
    uint cells = 1;
    bool inCpus, isCpu, enabled = true, hasId;
    ulong id;
    while (p < end)
    {
        if (end - p < 4)
            return Result.invalid;
        uint token = be32(f + p);
        p += 4;
        if (token == 1)
        {
            uint begin = p;
            while (p < end && f[p])
                ++p;
            if (p == end || depth >= 32)
                return Result.invalid;
            auto name = cast(const(char)[]) f[begin .. p];
            p = (p + 4) & ~3U;
            ++depth;
            if (name == "cpus" && depth == 2)
            {
                inCpus = true;
                cpuDepth = depth;
            }
            if (inCpus && depth == cpuDepth + 1 && name.length >= 4 && name[0 .. 4] == "cpu@")
            {
                isCpu = true;
                enabled = true;
                hasId = false;
            }
        }
        else if (token == 2)
        {
            if (!depth)
                return Result.invalid;
            if (isCpu && depth == cpuDepth + 1)
            {
                if (enabled && hasId)
                {
                    auto result = manager.discover(id);
                    if (result != Result.ok && result != Result.busy)
                        return result;
                }
                isCpu = false;
            }
            if (inCpus && depth == cpuDepth)
                inCpus = false;
            --depth;
        }
        else if (token == 3)
        {
            if (end - p < 8)
                return Result.invalid;
            uint bytes = be32(f + p), nameOffset = be32(f + p + 4);
            p += 8;
            if (bytes > end - p || nameOffset >= stringBytes)
                return Result.invalid;
            uint n = nameOffset;
            while (n < stringBytes && f[strings + n])
                ++n;
            if (n == stringBytes)
                return Result.invalid;
            auto name = cast(const(char)[]) f[strings + nameOffset .. strings + n];
            if (inCpus && depth == cpuDepth && name == "#address-cells")
            {
                if (bytes != 4)
                    return Result.invalid;
                cells = be32(f + p);
                if (!cells || cells > 2)
                    return Result.unsupported;
            }
            if (isCpu && depth == cpuDepth + 1 && name == "reg")
            {
                if (bytes != cells * 4)
                    return Result.invalid;
                id = cells == 2 ? cast(ulong) be32(f + p) << 32 | be32(f + p + 4) : be32(f + p);
                hasId = true;
            }
            if (isCpu && name == "status" && bytes >= 8 && f[p .. p + 8] == cast(const(ubyte)[]) "disabled")
                enabled = false;
            p = (p + bytes + 3) & ~3U;
        }
        else if (token == 9)
            return depth == 0 ? Result.ok : Result.invalid;
        else if (token != 4)
            return Result.invalid;
    }
    return Result.invalid;
}
