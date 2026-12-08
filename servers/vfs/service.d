module servers.vfs.service;
import abi.native;
import drivers.block.device : BlockDevice;
import servers.vfs.disk;
import servers.vfs.persistent : PersistentFiles;
import servers.storage.partition : Partition;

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
    private struct Mount
    {
        char[128] path;
        uint length;
        bool memory;
        DiskFilesystem disk;
    }

    private DiskFilesystem root;
    private PersistentFiles persistent;
    private Mount[8] mounts;
    Node[64] nodes;
    bool initialized;
    uint openHandles;
    /// Switch / to a verified clean EXT2/3/4 volume. Bootstrap initrd files are
    /// discarded only after successful mount, so a failed transition preserves
    /// recovery data. The default root image remains EXT4.
    private Result installRoot(DiskFilesystem candidate) @nogc nothrow
    {
        if (candidate.kind != FilesystemKind.ext2 && candidate.kind != FilesystemKind.ext3
                && candidate.kind != FilesystemKind.ext4)
            return Result.unsupported;
        root = candidate;
        persistent = PersistentFiles.init;
        mounts[] = Mount.init;
        nodes[] = Node.init;
        initialize();
        return Result.ok;
    }

    Result mountRoot(BlockDevice device) @nogc nothrow
    {
        if (openHandles)
            return Result.busy;
        DiskFilesystem candidate;
        auto result = candidate.mount(device);
        if (result != Result.ok)
            return result;
        return installRoot(candidate);
    }

    /// Install a discovered partition as / without silently scanning another
    /// partition. The caller supplies the exact MBR/GPT range from the table.
    Result mountRootPartition(BlockDevice device, Partition partition) @nogc nothrow
    {
        if (openHandles)
            return Result.busy;
        if (!partition.sectors)
            return Result.invalid;
        DiskFilesystem candidate;
        auto result = candidate.mount(device, partition.first, partition.sectors);
        if (result != Result.ok)
            return result;
        return installRoot(candidate);
    }

    /// Longest component-prefix routing; /disk never captures /diskette.
    private DiskFilesystem* filesystemFor(const(char)[] path, out const(char)[] relative) @nogc nothrow
    {
        Mount* selected;
        foreach (ref mount; mounts)
            if (mount.length && path.length >= mount.length
                    && path[0 .. mount.length] == mount.path[0 .. mount.length]
                    && (path.length == mount.length || path[mount.length] == '/')
                    && (selected is null || mount.length > selected.length))
                selected = &mount;
        relative = path;
        if (selected is null)
            return root.kind == FilesystemKind.none ? null : &root;
        if (selected.memory)
            return null;
        relative = path.length == selected.length ? "/" : path[selected.length .. $];
        return &selected.disk;
    }

    private Result mountSlot(const(char)[] path, out Mount* slot) @nogc nothrow
    {
        slot = null;
        if (!initialized || !validPath(path) || path == "/")
            return Result.invalid;
        if (openHandles)
            return Result.busy;
        if (persistent.mounted() && PersistentFiles.includes(path))
            return Result.busy;
        // Bootstrap mount points are new names beneath an existing RAM
        // directory (including /). Never duplicate or hide an owned RAM node.
        if (find(path) >= 0)
            return Result.busy;
        size_t slash = path.length - 1;
        while (slash && path[slash] != '/')
            --slash;
        int parent = find(path[0 .. slash ? slash : 1]);
        if (parent < 0 || nodes[parent].kind != NodeKind.directory)
            return Result.notFound;
        foreach (ref mount; mounts)
        {
            if (mount.length == path.length && mount.path[0 .. mount.length] == path)
                return Result.busy;
            if (!mount.length)
                slot = &mount;
        }
        // Attaching over live RAM nodes would make their ownership ambiguous.
        foreach (ref node; nodes)
            if (node.kind != NodeKind.unused && node.pathLength > path.length
                    && node.path[0 .. path.length] == path && node.path[path.length] == '/')
                return Result.busy;
        return slot is null ? Result.exhausted : Result.ok;
    }

    Result mountPersistent(BlockDevice device, Partition partition) @nogc nothrow
    {
        Mount* slot;
        auto result = mountSlot(PersistentFiles.mountPath, slot);
        if (result != Result.ok)
            return result;
        result = persistent.mount(device, partition.first, partition.sectors);
        if (result != Result.ok)
            return result;
        slot.path[0 .. PersistentFiles.mountPath.length] = PersistentFiles.mountPath;
        slot.length = PersistentFiles.mountPath.length;
        slot.memory = true;
        return Result.ok;
    }

    Result mountMemory(const(char)[] path) @nogc nothrow
    {
        Mount* slot;
        auto result = mountSlot(path, slot);
        if (result != Result.ok)
            return result;
        foreach (ref node; nodes)
            if (node.kind == NodeKind.unused)
            {
                foreach (i, character; path)
                    node.path[i] = character;
                node.pathLength = cast(uint) path.length;
                node.kind = NodeKind.directory;
                foreach (i, character; path)
                    slot.path[i] = character;
                slot.length = cast(uint) path.length;
                slot.memory = true;
                return Result.ok;
            }
        return Result.exhausted;
    }

    Result mountDisk(const(char)[] path, BlockDevice device, ulong first = 0, ulong sectors = 0,
            DiskAccess access = DiskAccess.readOnly) @nogc nothrow
    {
        Mount* slot;
        auto result = mountSlot(path, slot);
        if (result != Result.ok)
            return result;
        DiskFilesystem candidate;
        result = candidate.mount(device, first, sectors, access);
        if (result != Result.ok)
            return result;
        slot.disk = candidate;
        foreach (i, character; path)
                    slot.path[i] = character;
        slot.length = cast(uint) path.length;
        return Result.ok;
    }

    /** Mount an explicitly selected MBR/GPT partition. Discovery and format
     * detection remain separate so a corrupt table cannot silently mount a
     * different range. */
    Result mountPartition(const(char)[] path, BlockDevice device, Partition partition,
            DiskAccess access = DiskAccess.readOnly) @nogc nothrow
    {
        if (!partition.sectors)
            return Result.invalid;
        return mountDisk(path, device, partition.first, partition.sectors, access);
    }

    Result unmount(const(char)[] path) @nogc nothrow
    {
        if (!validPath(path) || path == "/")
            return Result.invalid;
        if (openHandles)
            return Result.busy;
        foreach (mount; mounts)
            if (mount.length > path.length && mount.path[0 .. path.length] == path
                    && mount.path[path.length] == '/')
                return Result.busy;
        foreach (ref mount; mounts)
            if (mount.length == path.length && mount.path[0 .. mount.length] == path)
            {
                if (path == PersistentFiles.mountPath)
                    persistent = PersistentFiles.init;
                foreach (ref node; nodes)
                    if (node.kind != NodeKind.unused && node.pathLength >= path.length
                            && node.path[0 .. path.length] == path
                            && (node.pathLength == path.length || node.path[path.length] == '/'))
                        node = Node.init;
                mount = Mount.init;
                return Result.ok;
            }
        return Result.notFound;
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
        if (!initialized || !validPath(path) || (kind != NodeKind.file && kind != NodeKind.directory))
            return Result.invalid;
        if (persistent.mounted() && PersistentFiles.includes(path))
        {
            if (path == PersistentFiles.mountPath)
                return Result.busy;
            return kind == NodeKind.file && !readOnly ? persistent.create(path) : Result.unsupported;
        }
        const(char)[] relative;
        if (filesystemFor(path, relative) !is null)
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

    Result readRoot(scope const(char)[] path, ulong offset, ubyte[] output, out size_t size) @nogc nothrow
    {
        size = 0;
        if (!validPath(path))
            return Result.invalid;
        if (persistent.mounted() && PersistentFiles.includes(path))
            return Result.denied;
        const(char)[] relative;
        auto disk = filesystemFor(path, relative);
        if (disk !is &root)
            return Result.denied;
        return root.read(relative, offset, output, size);
    }

    Result fileSize(scope const(char)[] path, out ulong bytes) @nogc nothrow
    {
        size_t count;
        return read(path, 0, null, count, &bytes);
    }

    Result read(scope const(char)[] path, ulong offset, ubyte[] output, out size_t size,
            ulong* fileBytes = null) @nogc nothrow
    {
        size = 0;
        if (!validPath(path))
            return Result.invalid;
        if (persistent.mounted() && PersistentFiles.includes(path))
            return persistent.read(path, offset, output, size, fileBytes);
        const(char)[] relative;
        auto disk = filesystemFor(path, relative);
        if (disk !is null)
            return disk.readFile(relative, offset, output, size, fileBytes);
        int i = find(path);
        if (i < 0)
            return Result.notFound;
        if (nodes[i].kind != NodeKind.file)
            return Result.invalid;
        if (fileBytes !is null)
            *fileBytes = nodes[i].length;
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
        if (persistent.mounted() && PersistentFiles.includes(path))
            return persistent.write(path, offset, input, size);
        const(char)[] relative;
        auto disk = filesystemFor(path, relative);
        if (disk !is null)
            return disk.write(relative, offset, input, size);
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
        if (persistent.mounted() && PersistentFiles.includes(path))
            return persistent.remove(path);
        const(char)[] relative;
        if (filesystemFor(path, relative) !is null)
            return Result.unsupported;
        foreach (mount; mounts)
            if (mount.length == path.length && mount.path[0 .. mount.length] == path)
                return Result.busy;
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
