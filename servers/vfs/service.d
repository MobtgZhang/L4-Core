module servers.vfs.service;
import abi.native;
import drivers.block.device : BlockDevice;
import servers.vfs.disk;

enum NodeKind : ubyte
{
    unused,
    directory,
    file
}

struct Node
{
    char[128] path;
    uint pathLength;
    NodeKind kind;
    bool readOnly;
    ubyte[2048] data;
    uint length;
}

struct Vfs
{
    private DiskFilesystem root;
    Node[64] nodes;
    bool initialized;
    /// Switch / to a verified EXT4 volume. Bootstrap initrd files are discarded
    /// only after successful mount, so a failed transition preserves recovery data.
    Result mountRoot(BlockDevice device) @nogc nothrow
    {
        DiskFilesystem candidate;
        auto result = candidate.mount(device);
        if (result != Result.ok)
            return result;
        if (candidate.kind != FilesystemKind.ext4)
            return Result.unsupported;
        root = candidate;
        nodes[] = Node.init;
        initialize();
        return Result.ok;
    }
    void initialize() @nogc nothrow
    {
        nodes[0].path[0] = '/';
        nodes[0].pathLength = 1;
        nodes[0].kind = NodeKind.directory;
        initialized = true;
    }

    static bool validPath(scope const(char)[] path) @nogc nothrow
    {
        if (!path.length || path.length >= 128 || path[0] != '/')
            return false;
        if (path.length == 1)
            return true;
        if (path[$ - 1] == '/')
            return false;
        size_t start = 1;
        for (size_t i = 1; i <= path.length; ++i)
        {
            if (i == path.length || path[i] == '/')
            {
                auto n = i - start;
                if (!n || (n == 1 && path[start] == '.') || (n == 2 && path[start] == '.' && path[start + 1] == '.'))
                    return false;
                start = i + 1;
            }
            else if (path[i] < 32 || path[i] == '\\')
                return false;
        }
        return true;
    }

    int find(scope const(char)[] path) const @nogc nothrow
    {
        foreach (i, ref n; nodes)
            if (n.kind != NodeKind.unused && n.pathLength == path.length && n.path[0 .. n.pathLength] == path)
                return cast(int) i;
        return -1;
    }

    Result create(scope const(char)[] path, NodeKind kind, bool readOnly = false) @nogc nothrow
    {
        if (!initialized || !validPath(path) || kind == NodeKind.unused)
            return Result.invalid;
        if (root.kind != FilesystemKind.none)
            return Result.unsupported;
        if (find(path) >= 0)
            return Result.busy;
        size_t slash = path.length - 1;
        while (slash && path[slash] != '/')
            --slash;
        auto parent = path[0 .. slash ? slash : 1];
        int p = find(parent);
        if (p < 0 || nodes[p].kind != NodeKind.directory)
            return Result.notFound;
        foreach (ref n; nodes)
            if (n.kind == NodeKind.unused)
            {
                foreach (j, c; path)
                    n.path[j] = c;
                n.pathLength = cast(uint) path.length;
                n.kind = kind;
                n.readOnly = readOnly;
                return Result.ok;
            }
        return Result.exhausted;
    }

    Result read(scope const(char)[] path, ulong offset, ubyte[] output, out size_t size) @nogc nothrow
    {
        size = 0;
        if (!validPath(path))
            return Result.invalid;
        int i = find(path);
        if (i < 0)
            return root.kind == FilesystemKind.none ? Result.notFound : root.read(path, offset, output, size);
        if (nodes[i].kind != NodeKind.file)
            return Result.invalid;
        if (offset >= nodes[i].length)
            return Result.ok;
        size = nodes[i].length - cast(size_t) offset;
        if (size > output.length)
            size = output.length;
        foreach (j; 0 .. size)
            output[j] = nodes[i].data[cast(size_t) offset + j];
        return Result.ok;
    }

    Result write(scope const(char)[] path, ulong offset, scope const(ubyte)[] input, out size_t size) @nogc nothrow
    {
        size = 0;
        if (!validPath(path))
            return Result.invalid;
        if (root.kind != FilesystemKind.none)
            return Result.unsupported;
        int i = find(path);
        if (i < 0)
            return Result.notFound;
        auto n = &nodes[i];
        if (n.kind != NodeKind.file)
            return Result.invalid;
        if (n.readOnly)
            return Result.denied;
        if (offset > n.data.length || input.length > n.data.length - offset)
            return Result.exhausted;
        if (offset > n.length)
            n.data[n.length .. cast(size_t) offset] = 0;
        foreach (j, c; input)
            n.data[cast(size_t) offset + j] = c;
        size = input.length;
        if (offset + size > n.length)
            n.length = cast(uint)(offset + size);
        return Result.ok;
    }

    Result remove(scope const(char)[] path) @nogc nothrow
    {
        if (!validPath(path) || path == "/")
            return Result.invalid;
        if (root.kind != FilesystemKind.none)
            return Result.unsupported;
        int i = find(path);
        if (i < 0)
            return Result.notFound;
        if (nodes[i].readOnly)
            return Result.denied;
        foreach (ref n; nodes)
            if (n.kind != NodeKind.unused && n.pathLength > path.length && n.path[0 .. path.length] == path && n
                    .path[path.length] == '/')
                return Result.busy;
        nodes[i] = Node.init;
        return Result.ok;
    }
}
