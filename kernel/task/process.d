module kernel.task.process;

import abi.native;
import kernel.task.model : Scheduler, ThreadState;

/**
 * Bounded process-management skeleton. A process owns an address-space token,
 * a resource owner identity and at most one initial scheduler thread. The
 * bootstrap execution path uses its own two fixed tasks; this table is the
 * reusable lifecycle model for a future root server / process manager.
 */
enum ProcessState : ubyte
{
    vacant,
    created,
    ready,
    running,
    suspended,
    stopped,
    failed
}

struct Process
{
    uint id;
    ulong parent;
    ulong addressSpace;
    ulong owner;
    uint thread;
    ProcessState state;
    int exitCode;
}

struct ProcessManager
{
    Process[32] processes;

    Result create(ulong parent, ulong addressSpace, ulong owner, out uint id) @nogc nothrow
    {
        id = 0;
        if (!addressSpace || !owner)
            return Result.invalid;
        if (parent && (parent >= processes.length || processes[parent].state == ProcessState.vacant))
            return Result.notFound;
        // One process owns one address space; a second process in the same space
        // would make its memory and thread ownership ambiguous.
        foreach (ref existing; processes)
            if (existing.state != ProcessState.vacant && existing.addressSpace == addressSpace)
                return Result.busy;
        for (uint i = 1; i < processes.length; ++i)
            if (processes[i].state == ProcessState.vacant)
            {
                processes[i] = Process(i, parent, addressSpace, owner, 0, ProcessState.created, 0);
                id = i;
                return Result.ok;
            }
        return Result.exhausted;
    }

    Result start(uint id, ref Scheduler scheduler) @nogc nothrow
    {
        if (id == 0 || id >= processes.length)
            return Result.invalid;
        auto process = &processes[id];
        if (process.state == ProcessState.vacant || process.state == ProcessState.stopped
                || process.state == ProcessState.failed)
            return Result.busy;
        if (process.thread == 0)
        {
            uint thread;
            auto result = scheduler.create(process.owner, 8, thread);
            if (result != Result.ok)
                return result;
            process.thread = thread;
        }
        else if (scheduler.threads[process.thread].state == ThreadState.stopped
                || scheduler.threads[process.thread].state == ThreadState.unused)
        {
            return Result.busy;
        }
        scheduler.threads[process.thread].state = ThreadState.ready;
        process.state = ProcessState.ready;
        return Result.ok;
    }

    Result run(uint id, ref Scheduler scheduler) @nogc nothrow
    {
        if (id == 0 || id >= processes.length)
            return Result.invalid;
        auto process = &processes[id];
        if (process.state != ProcessState.ready || process.thread == 0
                || scheduler.threads[process.thread].state != ThreadState.ready)
            return Result.busy;
        scheduler.threads[process.thread].state = ThreadState.running;
        process.state = ProcessState.running;
        return Result.ok;
    }

    Result suspend(uint id, ref Scheduler scheduler) @nogc nothrow
    {
        if (id == 0 || id >= processes.length)
            return Result.invalid;
        auto process = &processes[id];
        if (process.state != ProcessState.running || process.thread == 0)
            return Result.busy;
        scheduler.threads[process.thread].state = ThreadState.ready;
        scheduler.threads[process.thread].deadline = 0;
        process.state = ProcessState.suspended;
        return Result.ok;
    }

    Result resume(uint id, ref Scheduler scheduler) @nogc nothrow
    {
        if (id == 0 || id >= processes.length)
            return Result.invalid;
        auto process = &processes[id];
        if (process.state != ProcessState.suspended || process.thread == 0)
            return Result.busy;
        scheduler.threads[process.thread].state = ThreadState.ready;
        process.state = ProcessState.ready;
        return Result.ok;
    }

    Result stop(uint id, ref Scheduler scheduler, int exitCode = 0) @nogc nothrow
    {
        if (id == 0 || id >= processes.length)
            return Result.invalid;
        auto process = &processes[id];
        if (process.state == ProcessState.vacant)
            return Result.notFound;
        if (process.thread != 0)
            scheduler.threads[process.thread].state = ThreadState.stopped;
        process.thread = 0;
        process.state = ProcessState.stopped;
        process.exitCode = exitCode;
        return Result.ok;
    }

    /** A stopped process exposes its final code without relinquishing the slot.
     * Reaping is a separate lifecycle decision by the owner. */
    Result wait(uint id, out int code) @nogc nothrow
    {
        code = 0;
        if (id == 0 || id >= processes.length)
            return Result.invalid;
        auto process = &processes[id];
        if (process.state == ProcessState.vacant)
            return Result.notFound;
        if (process.state == ProcessState.stopped || process.state == ProcessState.failed)
        {
            code = process.exitCode;
            return Result.ok;
        }
        return Result.busy;
    }

    bool alive(uint id) const @nogc nothrow
    {
        if (id == 0 || id >= processes.length || processes[id].state == ProcessState.vacant)
            return false;
        return processes[id].state != ProcessState.stopped && processes[id].state != ProcessState.failed;
    }

    /** Reclaim a stopped slot. The parent relation of descendants remains
     * explicit until they are stopped or reaped by the owner policy. */
    Result reap(uint id) @nogc nothrow
    {
        if (id == 0 || id >= processes.length)
            return Result.invalid;
        auto process = &processes[id];
        if (process.state != ProcessState.stopped && process.state != ProcessState.failed)
            return Result.busy;
        processes[id] = Process.init;
        return Result.ok;
    }
}
