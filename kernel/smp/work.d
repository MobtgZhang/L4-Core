module kernel.smp.work;

import abi.native;
import core.atomic : atomicLoad, atomicStore, cas, MemoryOrder;
import kernel.sync : SpinLock;

alias WorkFunction = Result function(uint cpu, ulong argument, out ulong output) @nogc nothrow;
extern (C) alias Relax = void function() @nogc nothrow;

enum WorkState : uint { offline, idle, preparing, queued, running, completed, stopping, stopped }

struct WorkPool
{
    private struct Mailbox
    {
        shared uint state;
        SpinLock coordinator;
        ulong ticket, argument, output;
        WorkFunction function_;
        Result result;
    }

    private Mailbox[64] mailboxes;

    Result activate(uint cpu) @nogc nothrow
    {
        if (!cpu || cpu >= mailboxes.length)
            return Result.invalid;
        return cas(&mailboxes[cpu].state, cast(uint) WorkState.offline, cast(uint) WorkState.idle)
            ? Result.ok : Result.busy;
    }

    uint online() @nogc nothrow
    {
        uint count = 1; // The boot CPU is not a mailbox worker.
        foreach (ref mailbox; mailboxes[1 .. $])
        {
            auto state = atomicLoad!(MemoryOrder.acq)(mailbox.state);
            if (state != WorkState.offline && state != WorkState.stopped)
                ++count;
        }
        return count;
    }

    Result submit(uint cpu, WorkFunction function_, ulong argument, out ulong ticket) @nogc nothrow
    {
        ticket = 0;
        if (!cpu || cpu >= mailboxes.length || function_ is null)
            return Result.invalid;
        auto mailbox = &mailboxes[cpu];
        mailbox.coordinator.lock();
        scope (exit) mailbox.coordinator.unlock();
        if (!cas(&mailbox.state, cast(uint) WorkState.idle, cast(uint) WorkState.preparing))
            return Result.busy;
        if (mailbox.ticket == ulong.max)
        {
            atomicStore!(MemoryOrder.rel)(mailbox.state, cast(uint) WorkState.idle);
            return Result.exhausted;
        }
        ticket = ++mailbox.ticket;
        mailbox.function_ = function_;
        mailbox.argument = argument;
        mailbox.output = 0;
        atomicStore!(MemoryOrder.rel)(mailbox.state, cast(uint) WorkState.queued);
        return Result.ok;
    }

    Result collect(uint cpu, ulong ticket, out Result result, out ulong output) @nogc nothrow
    {
        result = Result.wouldBlock;
        output = 0;
        if (!cpu || cpu >= mailboxes.length || !ticket)
            return Result.invalid;
        auto mailbox = &mailboxes[cpu];
        mailbox.coordinator.lock();
        scope (exit) mailbox.coordinator.unlock();
        uint state = atomicLoad!(MemoryOrder.acq)(mailbox.state);
        if (ticket != mailbox.ticket || state == WorkState.idle || state == WorkState.stopped
                || state == WorkState.offline)
            return Result.stale;
        if (state != WorkState.completed)
            return Result.wouldBlock;
        result = mailbox.result;
        output = mailbox.output;
        atomicStore!(MemoryOrder.rel)(mailbox.state, cast(uint) WorkState.idle);
        return Result.ok;
    }

    Result cancel(uint cpu, ulong ticket) @nogc nothrow
    {
        if (!cpu || cpu >= mailboxes.length || !ticket)
            return Result.invalid;
        auto mailbox = &mailboxes[cpu];
        mailbox.coordinator.lock();
        scope (exit) mailbox.coordinator.unlock();
        auto state = atomicLoad!(MemoryOrder.acq)(mailbox.state);
        if (ticket != mailbox.ticket || state == WorkState.idle || state == WorkState.stopped
                || state == WorkState.stopping || state == WorkState.offline)
            return Result.stale;
        return cas(&mailbox.state, cast(uint) WorkState.queued, cast(uint) WorkState.idle)
            ? Result.ok : Result.busy;
    }

    Result requestStop(uint cpu) @nogc nothrow
    {
        if (!cpu || cpu >= mailboxes.length)
            return Result.invalid;
        return cas(&mailboxes[cpu].state, cast(uint) WorkState.idle, cast(uint) WorkState.stopping)
            ? Result.ok : Result.busy;
    }

    /// Poll once, allowing deterministic hosted tests without CPU instructions.
    bool poll(uint cpu) @nogc nothrow
    {
        if (!cpu || cpu >= mailboxes.length)
            return false;
        auto mailbox = &mailboxes[cpu];
        if (cas(&mailbox.state, cast(uint) WorkState.queued, cast(uint) WorkState.running))
        {
            mailbox.result = mailbox.function_(cpu, mailbox.argument, mailbox.output);
            atomicStore!(MemoryOrder.rel)(mailbox.state, cast(uint) WorkState.completed);
        }
        if (cas(&mailbox.state, cast(uint) WorkState.stopping, cast(uint) WorkState.stopped))
            return false;
        return atomicLoad(mailbox.state) != WorkState.stopped;
    }

    void run(uint cpu, Relax relax) @nogc nothrow
    {
        while (poll(cpu))
            if (relax !is null)
                relax();
    }
}

__gshared WorkPool workers;
