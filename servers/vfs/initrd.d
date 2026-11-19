module servers.vfs.initrd;
import abi.native;
import servers.vfs.service;

private bool octal(const(ubyte)[] field, out ulong value) @nogc nothrow
{
    value = 0;
    bool end;
    foreach (c; field)
    {
        if (!c || c == ' ')
        {
            if (value)
                end = true;
            continue;
        }
        if (end || c < '0' || c > '7' || value > (ulong.max >> 3))
            return false;
        value = (value << 3) + c - '0';
    }
    return true;
}
// USTAR, regular files and directories only; bounded data copied into RAMFS.
Result mountTar(ref Vfs fs, const(ubyte)[] image) @nogc nothrow
{
    size_t pos;
    while (pos <= image.length && image.length - pos >= 512)
    {
        auto h = image[pos .. pos + 512];
        bool zero = true;
        foreach (b; h)
            if (b)
            {
                zero = false;
                break;
            }
        if (zero)
            return Result.ok;
        if (h[257 .. 262] != cast(const(ubyte)[]) "ustar")
            return Result.invalid;
        ulong checksum, size;
        if (!octal(h[148 .. 156], checksum) || !octal(h[124 .. 136], size))
            return Result.invalid;
        ulong sum;
        foreach (i, b; h)
            sum += (i >= 148 && i < 156) ? 32 : b;
        if (sum != checksum || size > image.length - pos - 512)
            return Result.invalid;
        if (h[345])
            return Result.unsupported; // Prefix field; never silently truncate.
        size_t n;
        while (n < 100 && h[n])
            ++n;
        if (!n || n >= 100)
            return Result.invalid;
        char[128] buffer;
        buffer[0] = '/';
        buffer[1 .. n + 1] = cast(const(char)[]) h[0 .. n];
        bool directory = h[156] == '5';
        if (directory && buffer[n] == '/')
            --n;
        auto path = buffer[0 .. n + 1];
        if (!Vfs.validPath(path))
            return Result.invalid;
        if (h[156] != 0 && h[156] != '0' && !directory)
            return Result.unsupported;
        if (size > 2048)
            return Result.exhausted;
        auto err = fs.create(path, directory ? NodeKind.directory : NodeKind.file);
        if (err != Result.ok)
            return err;
        if (!directory)
        {
            size_t written;
            err = fs.write(path, 0, image[pos + 512 .. pos + 512 + cast(size_t) size], written);
            if (err != Result.ok)
                return err;
            fs.nodes[fs.find(path)].readOnly = true;
        }
        size_t padded = cast(size_t)((size + 511) & ~511UL);
        if (padded > image.length - pos - 512)
            return Result.invalid;
        pos += 512 + padded;
    }
    return Result.invalid;
}
