module servers.vfs.session;

import abi.native;
import servers.vfs.service;

enum OpenMode : uint { read = 1, write = 2 }

/** Owner-bound file descriptions with independent offsets and generation tags.
 * All calls are serialized by the service dispatcher. Mount changes are blocked
 * while descriptions exist, so a handle cannot silently change its backing disk.
 */
struct FileSessions
{
    private struct File
    {
        char[128] path;
        uint length, generation, mode;
        ulong owner, offset;
    }

    private File[32] files;

    private Result lookup(ulong owner, ulong handle, out File* file) @nogc nothrow
    {
        file = null;
        uint slot = cast(uint) handle;
        if (!slot || slot > files.length)
            return Result.stale;
        auto candidate = &files[slot - 1];
        if (!candidate.owner || candidate.generation != handle >> 32)
            return Result.stale;
        if (!owner || candidate.owner != owner)
            return Result.denied;
        file = candidate;
        return Result.ok;
    }

    Result open(ref Vfs fs, ulong owner, const(char)[] path, uint mode, out ulong handle) @nogc nothrow
    {
        handle = 0;
        if (!owner || !Vfs.validPath(path) || !mode || (mode & ~3U))
            return Result.invalid;
        uint owned;
        foreach (file; files)
            if (file.owner == owner)
                ++owned;
        if (owned >= 8)
            return Result.exhausted;
        ubyte[1] probe;
        size_t count;
        auto result = fs.read(path, 0, probe[0 .. 0], count);
        if (result != Result.ok)
            return result;
        if (mode & OpenMode.write)
        {
            result = fs.write(path, 0, probe[0 .. 0], count);
            if (result != Result.ok)
                return result;
        }
        foreach (index, ref file; files)
            if (!file.owner && file.generation < 0x7fffffff)
            {
                ++file.generation;
                file.owner = owner;
                file.offset = 0;
                file.mode = mode;
                foreach (i, character; path)
                    file.path[i] = character;
                file.length = cast(uint) path.length;
                handle = (cast(ulong) file.generation << 32) | (index + 1);
                ++fs.openHandles;
                return Result.ok;
            }
        return Result.exhausted;
    }

    Result read(ref Vfs fs, ulong owner, ulong handle, ubyte[] output, out size_t count) @nogc nothrow
    {
        count = 0;
        File* file;
        auto result = lookup(owner, handle, file);
        if (result != Result.ok)
            return result;
        if (!(file.mode & OpenMode.read))
            return Result.denied;
        result = fs.read(file.path[0 .. file.length], file.offset, output, count);
        if (result == Result.ok)
            file.offset += count;
        return result;
    }

    Result write(ref Vfs fs, ulong owner, ulong handle, const(ubyte)[] input, out size_t count) @nogc nothrow
    {
        count = 0;
        File* file;
        auto result = lookup(owner, handle, file);
        if (result != Result.ok)
            return result;
        if (!(file.mode & OpenMode.write))
            return Result.denied;
        result = fs.write(file.path[0 .. file.length], file.offset, input, count);
        if (result == Result.ok)
            file.offset += count;
        return result;
    }

    Result seek(ulong owner, ulong handle, ulong offset) @nogc nothrow
    {
        File* file;
        auto result = lookup(owner, handle, file);
        if (result == Result.ok)
            file.offset = offset;
        return result;
    }

    Result fileSize(ref Vfs fs, ulong owner, ulong handle, out ulong bytes) @nogc nothrow
    {
        File* file;
        auto result = lookup(owner, handle, file);
        return result == Result.ok ? fs.fileSize(file.path[0 .. file.length], bytes) : result;
    }

    Result seekEnd(ref Vfs fs, ulong owner, ulong handle, long displacement) @nogc nothrow
    {
        File* file;
        auto result = lookup(owner, handle, file);
        if (result != Result.ok)
            return result;
        ulong bytes;
        result = fs.fileSize(file.path[0 .. file.length], bytes);
        if (result != Result.ok)
            return result;
        if (displacement < 0 && bytes < 0UL - cast(ulong) displacement)
            return Result.invalid;
        if (displacement >= 0 && bytes > ulong.max - cast(ulong) displacement)
            return Result.overflow;
        file.offset = bytes + cast(ulong) displacement;
        return Result.ok;
    }

    Result close(ref Vfs fs, ulong owner, ulong handle) @nogc nothrow
    {
        File* file;
        auto result = lookup(owner, handle, file);
        if (result == Result.ok)
        {
            file.owner = 0;
            --fs.openHandles;
        }
        return result;
    }

    void closeOwner(ref Vfs fs, ulong owner) @nogc nothrow
    {
        foreach (ref file; files)
            if (owner && file.owner == owner)
            {
                file.owner = 0;
                --fs.openHandles;
            }
    }

    Result remove(ref Vfs fs, const(char)[] path) @nogc nothrow
    {
        foreach (file; files)
            if (file.owner && file.length == path.length && file.path[0 .. file.length] == path)
                return Result.busy;
        return fs.remove(path);
    }
}
