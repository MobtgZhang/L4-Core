module kernel.capability.space;
import abi.native;

// Serialized by the kernel lock. 64-bit selectors = generation:32 | slot:32.
struct CapabilitySpace
{
    struct Slot
    {
        ulong object;
        uint rights;
        uint generation = 1;
        ObjectKind kind;
        private Slot* parent;
        private Slot* firstChild;
        private Slot* previousSibling;
        private Slot* nextSibling;
    }

    Slot[128] slots;
    Result create(ulong object, ObjectKind kind, uint rights, out ulong handle) @nogc nothrow
    {
        handle = 0;
        if (!object || kind == ObjectKind.none || !rights || (rights & ~cast(uint) Rights.all))
            return Result.invalid;
        for (uint i = 1; i < slots.length; ++i)
            if (slots[i].kind == ObjectKind.none && slots[i].generation)
                return createAt(i, object, kind, rights, handle);
        return Result.exhausted;
    }

    Result createAt(uint index, ulong object, ObjectKind kind, uint rights, out ulong handle) @nogc nothrow
    {
        handle = 0;
        if (!index || index >= slots.length || !object || kind == ObjectKind.none || !rights
                || (rights & ~cast(uint) Rights.all))
            return Result.invalid;
        uint generation = slots[index].generation;
        if (!generation || slots[index].kind != ObjectKind.none)
            return Result.busy;
        slots[index] = Slot(object, rights, generation, kind);
        handle = (cast(ulong) generation << 32) | index;
        return Result.ok;
    }

    Result lookup(ulong handle, uint rights, out Slot* slot) @nogc nothrow
    {
        slot = null;
        uint i = cast(uint) handle, g = cast(uint)(handle >> 32);
        if (!i || i >= slots.length || !g || slots[i].generation != g || slots[i].kind == ObjectKind.none)
            return Result.stale;
        if ((slots[i].rights & rights) != rights)
            return Result.denied;
        slot = &slots[i];
        return Result.ok;
    }

    Result derive(ulong source, uint rights, out ulong child) @nogc nothrow
    {
        return deriveTo(source, rights, this, child);
    }

    Result canDerive(ulong source, uint rights) @nogc nothrow
    {
        if (!rights || (rights & ~cast(uint) Rights.all))
            return Result.invalid;
        Slot* parent;
        return lookup(source, rights | Rights.grant, parent);
    }

    Result deriveTo(ulong source, uint rights, ref CapabilitySpace target, out ulong child) @nogc nothrow
    {
        child = 0;
        auto result = canDerive(source, rights);
        if (result != Result.ok)
            return result;
        auto parent = &slots[cast(uint) source];
        result = target.create(parent.object, parent.kind, rights, child);
        if (result != Result.ok)
            return result;
        auto descendant = &target.slots[cast(uint) child];
        descendant.parent = parent;
        descendant.nextSibling = parent.firstChild;
        if (parent.firstChild !is null)
            parent.firstChild.previousSibling = descendant;
        parent.firstChild = descendant;
        return Result.ok;
    }

    Result revoke(ulong handle) @nogc nothrow
    {
        Slot* s;
        auto e = lookup(handle, Rights.control, s);
        if (e != Result.ok)
            return e;
        eraseTree(s);
        return Result.ok;
    }

    void clear(uint preserveSlot = 0) @nogc nothrow
    {
        foreach (index, ref slot; slots)
            if (index != preserveSlot && slot.kind != ObjectKind.none)
                eraseTree(&slot);
    }

    private static void eraseTree(Slot* root) @nogc nothrow
    {
        auto node = root;
        while (true)
        {
            if (node.firstChild !is null)
            {
                node = node.firstChild;
                continue;
            }
            auto parent = node.parent;
            if (node.previousSibling !is null)
                node.previousSibling.nextSibling = node.nextSibling;
            else if (parent !is null)
                parent.firstChild = node.nextSibling;
            if (node.nextSibling !is null)
                node.nextSibling.previousSibling = node.previousSibling;
            uint generation = node.generation + 1;
            *node = Slot.init;
            node.generation = generation;
            if (node is root)
                return;
            node = parent;
        }
    }
}
