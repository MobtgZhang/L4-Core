module kernel.sync;

import abi.native;
import core.atomic : atomicLoad, atomicStore, cas, MemoryOrder;

/**
 * Bounded kernel synchronization primitives.
 *
 * The bootstrap CPU serializes kernel state, so these locks do not provide
 * a blocking wait implementation. A spin lock is acquired with CAS and the
 * caller must retry or, when it is the sole coordinator, acquire it directly.
 * A mutex carries an owner identity so an unlock by another task is rejected.
 */
struct SpinLock
{
    shared uint word;

    Result tryLock() @nogc nothrow
    {
        return cas(&word, 0U, 1U) ? Result.ok : Result.busy;
    }

    void lock() @nogc nothrow
    {
        while (!cas(&word, 0U, 1U))
        {
        }
    }

    void unlock() @nogc nothrow
    {
        atomicStore!(MemoryOrder.rel)(word, 0U);
    }

    bool held() @nogc nothrow
    {
        return atomicLoad!(MemoryOrder.acq)(word) != 0;
    }
}

/** Ownership-checked mutex. It is not recursive; a task cannot unlock an
 * acquisition made by another task. `owner` is only written while the CAS
 * transition from free to held succeeds, and kernel callers serialize that
 * transition. */
struct Mutex
{
    shared uint state;
    ulong owner;

    Result tryLock(ulong id) @nogc nothrow
    {
        if (!id)
            return Result.invalid;
        if (!cas(&state, 0U, 1U))
            return Result.busy;
        owner = id;
        return Result.ok;
    }

    Result unlock(ulong id) @nogc nothrow
    {
        if (!id)
            return Result.invalid;
        if (owner != id)
            return Result.denied;
        owner = 0;
        atomicStore!(MemoryOrder.rel)(state, 0U);
        return Result.ok;
    }

    Result holder(out ulong id) @nogc nothrow
    {
        id = owner;
        return atomicLoad!(MemoryOrder.acq)(state) != 0 ? Result.ok : Result.busy;
    }
}
