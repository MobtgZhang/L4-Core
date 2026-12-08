module servers.vfs.volume;

import abi.native : Result;
import drivers.block.device : BlockDevice;

// Decode disk structures explicitly: neither alignment nor host struct packing
// is part of an on-disk filesystem format.
ushort le16(const(ubyte)[] bytes, size_t at) @nogc nothrow
{
    return cast(ushort)(bytes[at] | cast(uint) bytes[at + 1] << 8);
}

uint le32(const(ubyte)[] bytes, size_t at) @nogc nothrow
{
    return le16(bytes, at) | cast(uint) le16(bytes, at + 2) << 16;
}

ulong le64(const(ubyte)[] bytes, size_t at) @nogc nothrow
{
    return le32(bytes, at) | cast(ulong) le32(bytes, at + 4) << 32;
}

uint crc32(uint crc, scope const(ubyte)[] bytes) @nogc nothrow
{
    foreach (value; bytes)
    {
        crc ^= value;
        foreach (bit; 0 .. 8)
            crc = (crc >> 1) ^ (0xedb88320U & (0U - (crc & 1)));
    }
    return crc;
}

/// A bounded byte view of a volume. All offsets remain relative to this view.
/// The owner keeps the device alive and serializes calls into filesystem readers.
struct Volume
{
    BlockDevice disk;
    ulong start, sectors;

    Result attach(BlockDevice device, ulong first = 0, ulong length = 0) @nogc nothrow
    {
        this = Volume.init;
        if (first >= device.sectors)
            return Result.invalid;
        if (length == 0)
            length = device.sectors - first;
        if (length > device.sectors - first || length > ulong.max / 512)
            return Result.invalid;
        disk = device;
        start = first;
        sectors = length;
        return Result.ok;
    }

    Result read(ulong offset, ubyte[] output) @nogc nothrow
    {
        ulong bytes = sectors * 512;
        if (offset > bytes || output.length > bytes - offset)
            return Result.invalid;
        ubyte[512] buffer;
        size_t done;
        while (done < output.length)
        {
            auto result = disk.read(start + offset / 512, buffer[]);
            if (result != Result.ok)
                return result;
            size_t within = cast(size_t)(offset % 512);
            size_t count = 512 - within;
            if (count > output.length - done)
                count = output.length - done;
            output[done .. done + count] = buffer[within .. within + count];
            done += count;
            offset += count;
        }
        return Result.ok;
    }

    Result overwrite(ulong offset, scope const(ubyte)[] input, out size_t done) @nogc nothrow
    {
        done = 0;
        ulong bytes = sectors * 512;
        if (offset > bytes || input.length > bytes - offset)
            return Result.invalid;
        ubyte[512] buffer;
        while (done < input.length)
        {
            auto sector = start + offset / 512;
            size_t within = cast(size_t)(offset % 512);
            size_t count = 512 - within;
            if (count > input.length - done)
                count = input.length - done;
            auto source = input[done .. done + count];
            if (count != 512)
            {
                auto result = disk.read(sector, buffer[]);
                if (result != Result.ok)
                    return result;
                buffer[within .. within + count] = source;
                source = buffer[];
            }
            auto result = disk.write(sector, source);
            if (result != Result.ok)
                return result;
            done += count;
            offset += count;
        }
        return Result.ok;
    }
}

/// Canonical absolute paths; no implicit case conversion or traversal aliases.
bool validDiskPath(const(char)[] path) @nogc nothrow
{
    if (path.length < 2 || path.length > 1024 || path[0] != '/' || path[$ - 1] == '/')
        return false;
    size_t start = 1;
    foreach (at; 1 .. path.length + 1)
    {
        if (at == path.length || path[at] == '/')
        {
            auto name = path[start .. at];
            if (name.length == 0 || name == "." || name == "..")
                return false;
            start = at + 1;
        }
        else if (path[at] < 32 || path[at] == '\\')
            return false;
    }
    return true;
}
