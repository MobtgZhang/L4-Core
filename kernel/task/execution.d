module kernel.task.execution;

import abi.native;
import kernel.capability.space;
import kernel.ipc.endpoint;
import kernel.task.model;
import kernel.memory.space;
import kernel.memory.physical : PhysicalAllocator;
import kernel.task.services;

/// Register-independent return values, translated to CPU registers by arch/.
struct Completion
{
    ulong result;
    ulong word;
    ulong replyToken;
}

/**
 * Execution policy for the two initial isolated tasks.
 *
 * The boot CPU executes kernel entries with interrupts masked. APs currently
 * execute independent kernel work queues; they never access this scheduler.
 * A global kernel lock is required before extending it to SMP task
 * execution. Keeping saved CPU frames in arch/ avoids leaking register layouts
 * into IPC and capability policy.
 */
struct Execution
{
    Scheduler scheduler;
    CapabilitySpace[2] capabilities;
    Endpoint endpoint;
    Completion[2] completions;
    bool[2] pending;
    bool[2] blocked;
    UserMemory[2] memory;
    KernelServices* services;
    private PhysicalAllocator* resourceAllocator;
    private ulong baselinePages;
    ulong ticks;
    uint sends, calls, replies, receives, timeouts, denied, stale, exceptions;

    Result initialize(KernelServices* services = null) @nogc nothrow
    {
        this.services = services;
        foreach (index; 0 .. capabilities.length)
        {
            uint threadId;
            ulong selector;
            auto result = scheduler.create(index + 1, 8, threadId);
            if (result != Result.ok)
                return result;
            result = capabilities[index].create(1, ObjectKind.endpoint, Rights.all, selector);
            if (result != Result.ok || selector != 0x1_0000_0001UL)
                return Result.invalid;
            result = capabilities[index].create(1, ObjectKind.device, Rights.write, selector);
            if (result != Result.ok || selector != consoleCapability)
                return Result.invalid;
        }
        scheduler.threads[1].state = ThreadState.running;
        scheduler.cursor = 1;
        return Result.ok;
    }

    static bool handles(ulong number) @nogc nothrow
    {
        return number <= Syscall.uname;
    }

    private void setError(uint index, Result result) @nogc nothrow
    {
        completions[index].result = cast(ulong)-cast(long) result;
        if (result == Result.denied)
            ++denied;
        if (result == Result.stale)
            ++stale;
    }

    void invoke(uint index, ulong number, ulong argument, ulong word, ulong timeout) @nogc nothrow
    {
        uint threadId = index + 1;
        completions[index] = Completion.init;
        pending[index] = true;
        blocked[index] = false;
        if (!handles(number))
        {
            setError(index, Result.unsupported);
            return;
        }
        if (number == Syscall.yield_)
            return;
        if (number == Syscall.abiVersion)
        {
            completions[index].result = nativeAbiVersion;
            return;
        }
        if (number == Syscall.exit_)
        {
            stop(index);
            return;
        }
        if (number == Syscall.write || number >= Syscall.memoryReserve)
        {
            long result = services is null ? -cast(long) Result.unsupported
                : services.invoke(index + 1, memory[index], capabilities[index], number, argument, word, timeout);
            completions[index].result = cast(ulong) result;
            return;
        }
        Message message;
        message.length = 1;
        message.words[0] = word;

        if (number == Syscall.ipcReply)
        {
            auto result = endpoint.reply(scheduler, threadId, argument, message);
            if (result == Result.ok)
                ++replies;
            else
                setError(index, result);
            return;
        }
        if (number == Syscall.capDerive)
        {
            if (word > uint.max)
            {
                setError(index, Result.invalid);
                return;
            }
            ulong child;
            auto result = capabilities[index].derive(argument, cast(uint) word, child);
            if (result == Result.ok)
                completions[index].result = child;
            else
                setError(index, result);
            return;
        }
        if (number == Syscall.capRevoke)
        {
            auto result = capabilities[index].revoke(argument);
            if (result != Result.ok)
                setError(index, result);
            return;
        }

        CapabilitySpace.Slot* capability;
        uint rights = number == Syscall.ipcReceive ? Rights.read : Rights.write;
        auto result = capabilities[index].lookup(argument, rights, capability);
        if (result != Result.ok)
        {
            setError(index, result);
            return;
        }
        if (capability.kind != ObjectKind.endpoint || capability.object != 1)
        {
            setError(index, Result.invalid);
            return;
        }
        if (timeout > ulong.max - ticks)
        {
            setError(index, Result.overflow);
            return;
        }
        ulong deadline = timeout == 0 ? 0 : ticks + timeout;
        switch (number)
        {
        case Syscall.ipcSend:
            result = endpoint.send(scheduler, threadId, message, deadline);
            if (result == Result.ok || result == Result.wouldBlock)
                ++sends;
            break;
        case Syscall.ipcCall:
            result = endpoint.call(scheduler, threadId, message, deadline);
            if (result == Result.wouldBlock)
                ++calls;
            break;
        case Syscall.ipcReceive:
            result = endpoint.receive(scheduler, threadId, deadline);
            if (result == Result.ok || result == Result.wouldBlock)
                ++receives;
            if (result == Result.ok)
            {
                completions[index].word = scheduler.threads[threadId].message.words[0];
                completions[index].replyToken = scheduler.threads[threadId].replyToken;
            }
            break;
        default:
            result = Result.unsupported;
            break;
        }
        blocked[index] = result == Result.wouldBlock;
        if (result != Result.ok && result != Result.wouldBlock)
            setError(index, result);
    }

    void tick() @nogc nothrow
    {
        advance(1);
    }

    void advance(ulong elapsed) @nogc nothrow
    {
        if (elapsed > ulong.max - ticks)
            ticks = ulong.max;
        else
            ticks += elapsed;
        endpoint.expire(scheduler, ticks);
    }

    void stop(uint index) @nogc nothrow
    {
        if (!alive(index))
            return;
        endpoint.cancel(scheduler, index + 1);
        scheduler.threads[index + 1].state = ThreadState.stopped;
        memory[index].clear();
        if (services !is null)
            services.closeOwner(index + 1);
    }

    void stopFault(uint index) @nogc nothrow
    {
        if (alive(index))
            ++exceptions;
        stop(index);
    }

    bool alive(uint index) const @nogc nothrow
    {
        auto state = scheduler.threads[index + 1].state;
        return state != ThreadState.stopped && state != ThreadState.unused;
    }

    /// Start accounting after architecture-owned image, stack and table setup.
    /// Those bootstrap allocations remain pinned; anonymous frames are reclaimable.
    void beginResourceAccounting(ref PhysicalAllocator allocator) @nogc nothrow
    {
        resourceAllocator = &allocator;
        baselinePages = allocator.available;
    }

    bool resourcesReclaimed() const @nogc nothrow
    {
        if (resourceAllocator is null || resourceAllocator.available != baselinePages)
            return false;
        foreach (index; 0 .. memory.length)
            if (alive(cast(uint) index) || memory[index].faults < 4)
                return false;
        return services !is null && services.filesystem !is null
            && services.filesystem.openHandles == 0;
    }

    /// Return the next task index, or uint.max if none is runnable.
    uint next(uint previous) @nogc nothrow
    {
        scheduler.yield_(previous + 1);
        uint threadId = scheduler.next();
        return threadId == 0 ? uint.max : threadId - 1;
    }

    bool resume(uint index, out Completion completion) @nogc nothrow
    {
        completion = Completion.init;
        if (!pending[index])
            return false;
        if (blocked[index])
        {
            auto thread = &scheduler.threads[index + 1];
            completions[index].result = cast(ulong)-cast(long) thread.completion;
            completions[index].word = thread.message.words[0];
            completions[index].replyToken = thread.replyToken;
            if (thread.completion == Result.cancelled)
                ++timeouts;
        }
        completion = completions[index];
        pending[index] = false;
        blocked[index] = false;
        return true;
    }

    bool testsPassed() const @nogc nothrow
    {
        return exceptions >= 2 && sends >= 2 && receives >= 2 && calls != 0 && replies != 0
            && timeouts != 0 && denied != 0 && stale >= 2;
    }
}
