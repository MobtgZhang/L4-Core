module kernel.capability.space;
import abi.native;

// Serialized by the kernel lock. 64-bit selectors = generation:32 | slot:32.
struct CapabilitySpace
{
    struct Slot
    {
        ulong object;
        ulong parent;
        uint rights;
        uint generation = 1;
        ObjectKind kind;
    }

    Slot[128] slots;
    Result create(ulong object, ObjectKind kind, uint rights, out ulong handle) @nogc nothrow
    {
        handle = 0;
        if (!object || kind == ObjectKind.none || !rights || (rights & ~cast(uint) Rights.all))
            return Result.invalid;
        for (uint i = 1; i < slots.length; ++i)
            if (slots[i].kind == ObjectKind.none && slots[i].generation)
            {
                auto g = slots[i].generation;
                slots[i] = Slot(object, 0, rights, g, kind);
                handle = (cast(ulong) g << 32) | i;
                return Result.ok;
            }
        return Result.exhausted;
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
        child = 0;
        Slot* s;
        auto e = lookup(source, rights | Rights.grant, s);
        if (e != Result.ok)
            return e;
        e = create(s.object, s.kind, rights, child);
        if (e == Result.ok)
            slots[cast(uint) child].parent = source;
        return e;
    }

    Result revoke(ulong handle) @nogc nothrow
    {
        Slot* s;
        auto e = lookup(handle, Rights.control, s);
        if (e != Result.ok)
            return e;
        eraseTree(handle);
        return Result.ok;
    }

    private void eraseTree(ulong handle) @nogc nothrow
    {
        // At most 127 nodes; generation wrap permanently retires the slot.
        for (uint i = 1; i < slots.length; ++i)
            if (slots[i].kind != ObjectKind.none && slots[i].parent == handle)
                eraseTree((cast(ulong) slots[i].generation << 32) | i);
        auto s = &slots[cast(uint) handle];
        s.kind = ObjectKind.none;
        s.object = s.parent = 0;
        s.rights = 0;
        ++s.generation;
    }
}
