module runtime.memory;

// Compiler-generated C memory helpers shared by loader, kernel and user code.

extern (C) @nogc nothrow
{
    void* memcpy(void* dest, const(void)* source, size_t n)
    {
        auto d = cast(ubyte*) dest;
        auto s = cast(const(ubyte)*) source;
        foreach (i; 0 .. n)
        {
            import core.volatile : volatileLoad, volatileStore;

            volatileStore(d + i, volatileLoad(cast(ubyte*)(s + i)));
        }
        return dest;
    }

    void* memset(void* dest, int value, size_t n)
    {
        import core.volatile : volatileStore;

        foreach (i; 0 .. n)
            volatileStore(cast(ubyte*) dest + i, cast(ubyte) value);
        return dest;
    }

    void* memmove(void* dest, const(void)* source, size_t n)
    {
        auto d = cast(ubyte*) dest;
        auto s = cast(const(ubyte)*) source;
        if (d < s)
            return memcpy(dest, source, n);
        for (size_t i = n; i; --i)
        {
            import core.volatile : volatileLoad, volatileStore;

            volatileStore(d + i - 1, volatileLoad(cast(ubyte*)(s + i - 1)));
        }
        return dest;
    }

    int memcmp(const(void)* a, const(void)* b, size_t n)
    {
        auto x = cast(const(ubyte)*) a, y = cast(const(ubyte)*) b;
        foreach (i; 0 .. n)
            if (x[i] != y[i])
                return x[i] < y[i] ? -1 : 1;
        return 0;
    }

    int bcmp(const(void)* a, const(void)* b, size_t n)
    {
        return memcmp(a, b, n);
    }
}
