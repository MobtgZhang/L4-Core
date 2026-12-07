module kernel.task.execution;

import abi.native;
import kernel.capability.space;
import kernel.ipc.endpoint;
import kernel.task.model;
import kernel.memory.space;
import kernel.memory.physical : PhysicalAllocator;
import kernel.task.services;
import kernel.task.backing : ContextFrames;
import kernel.task.image : stageUserImage;

/// Register-independent return values, translated to CPU registers by arch/.
struct Completion
{
    ulong result;
    ulong word;
    ulong replyToken;
}

/**
 * Execution policy for isolated tasks on the boot CPU.
 *
 * The boot CPU executes kernel entries with interrupts masked. APs currently
 * execute independent kernel work queues; they never access this scheduler.
 * A global kernel lock is required before extending it to SMP task
 * execution. Keeping saved CPU frames in arch/ avoids leaking register layouts
 * into IPC and capability policy.
 */
struct Execution
{
    enum bootstrapTasks = 2;
    enum taskLimit = 4;
    alias CreateContext = Result function(ref PhysicalAllocator, uint) @nogc nothrow;

    private struct Child
    {
        uint generation = 1;
        uint parent;
        int exitCode;
        bool contextReclaimed;
        ulong faultAddress;
        uint faultAccess;
        ulong offeredCapability;
        uint offeredRights;
    }

    Scheduler scheduler;
    CapabilitySpace[taskLimit] capabilities;
    Endpoint endpoint;
    Completion[taskLimit] completions;
    bool[taskLimit] pending;
    bool[taskLimit] blocked;
    UserMemory[taskLimit] memory;
    ContextFrames[taskLimit] backing;
    private Child[taskLimit - bootstrapTasks] children;
    KernelServices* services;
    private PhysicalAllocator* resourceAllocator;
    private CreateContext buildContext;
    private ulong baselinePages;
    private bool cleanupFailed;
    ulong ticks;
    uint sends, calls, replies, receives, timeouts, denied, stale, exceptions;

    Result initialize(KernelServices* services, CreateContext buildContext) @nogc nothrow
    {
        if (buildContext is null)
            return Result.invalid;
        this.services = services;
        this.buildContext = buildContext;
        foreach (index; 0 .. bootstrapTasks)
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
            result = capabilities[index].create(1, ObjectKind.factory, Rights.control, selector);
            if (result != Result.ok || selector != bootstrapFactoryCapability)
                return Result.invalid;
        }
        foreach (index; bootstrapTasks .. taskLimit)
        {
            ulong selector;
            auto result = capabilities[index].createAt(cast(uint) consoleCapability,
                1, ObjectKind.device, Rights.write, selector);
            if (result != Result.ok || selector != consoleCapability)
                return Result.invalid;
        }
        scheduler.threads[1].state = ThreadState.running;
        scheduler.cursor = 1;
        return Result.ok;
    }

    static bool handles(ulong number) @nogc nothrow
    {
        return number <= Syscall.capTake;
    }

    private Result spawn(uint parent, ulong factory, ulong pathAddress, ulong pathLength,
            out ulong handle) @nogc nothrow
    {
        CapabilitySpace.Slot* authority;
        auto result = capabilities[parent].lookup(factory, Rights.control, authority);
        if (result != Result.ok)
            return result;
        if (authority.kind != ObjectKind.factory || authority.object != 1)
            return Result.denied;
        if (!pathLength || pathLength >= 128)
            return Result.invalid;
        if (services is null || services.filesystem is null)
            return Result.unsupported;
        reapInactive(parent);
        foreach (uint slot, ref child; children)
            if (child.generation && !child.parent)
            {
                uint index = slot + bootstrapTasks;
                auto thread = &scheduler.threads[index + 1];
                if (thread.state != ThreadState.unused)
                    return Result.busy;
                char[127] path;
                auto input = path[0 .. cast(size_t) pathLength];
                result = memory[parent].copyIn(pathAddress, cast(ubyte[]) input);
                if (result != Result.ok)
                    return result;
                result = stageUserImage(&services.filesystem.readRoot, input);
                if (result != Result.ok)
                    return result;
                result = buildContext(*resourceAllocator, index);
                if (result != Result.ok)
                {
                    if (backing[index].release(*resourceAllocator) != Result.ok)
                        cleanupFailed = true;
                    return result;
                }
                *thread = Thread.init;
                thread.id = index + 1;
                thread.task = index + 1;
                thread.priority = 8;
                thread.state = ThreadState.ready;
                child.parent = parent + 1;
                child.contextReclaimed = false;
                child.faultAccess = 0;
                child.offeredCapability = 0;
                child.offeredRights = 0;
                memory[index].delegated = true;
                handle = (cast(ulong) child.generation << 32) | (index + 1);
                pending[index] = blocked[index] = false;
                return Result.ok;
            }
        return Result.exhausted;
    }

    private void forgetChild(uint index) @nogc nothrow
    {
        auto child = &children[index - bootstrapTasks];
        ++child.generation;
        child.parent = 0;
        scheduler.threads[index + 1] = Thread.init;
    }

    private Result findChild(uint parent, ulong handle, out uint index) @nogc nothrow
    {
        uint threadId = cast(uint) handle;
        if (threadId <= bootstrapTasks || threadId > taskLimit)
            return Result.stale;
        index = threadId - 1;
        auto child = &children[index - bootstrapTasks];
        if (!child.parent || child.generation != cast(uint)(handle >> 32))
            return Result.stale;
        if (child.parent != parent + 1)
            return Result.denied;
        return Result.ok;
    }

    private Result waitChild(uint parent, ulong handle, out ulong code) @nogc nothrow
    {
        uint index;
        auto result = findChild(parent, handle, index);
        if (result != Result.ok)
            return result;
        reapInactive(parent);
        auto child = &children[index - bootstrapTasks];
        if (!child.contextReclaimed)
            return Result.wouldBlock;
        code = cast(ulong) cast(long) child.exitCode;
        forgetChild(index);
        return Result.ok;
    }

    private Result offerCapability(uint parent, ulong handle, ulong source, ulong rights) @nogc nothrow
    {
        if (rights > uint.max)
            return Result.invalid;
        uint index;
        auto result = findChild(parent, handle, index);
        if (result != Result.ok)
            return result;
        if (!alive(index))
            return Result.stale;
        auto child = &children[index - bootstrapTasks];
        if (child.offeredCapability)
            return Result.busy;
        result = capabilities[parent].canDerive(source, cast(uint) rights);
        if (result != Result.ok)
            return result;
        child.offeredCapability = source;
        child.offeredRights = cast(uint) rights;
        return Result.ok;
    }

    private Result takeCapability(uint index, out ulong selector) @nogc nothrow
    {
        if (index < bootstrapTasks)
            return Result.denied;
        auto child = &children[index - bootstrapTasks];
        if (!child.offeredCapability)
            return Result.wouldBlock;
        auto result = capabilities[child.parent - 1].deriveTo(child.offeredCapability,
            child.offeredRights, capabilities[index], selector);
        if (result != Result.exhausted)
        {
            child.offeredCapability = 0;
            child.offeredRights = 0;
        }
        return result;
    }

    Result handleUserFault(uint index, ulong address, uint access) @nogc nothrow
    {
        auto result = memory[index].fault(address, access);
        if (result != Result.wouldBlock)
            return result;
        auto child = &children[index - bootstrapTasks];
        child.faultAddress = address & ~4095UL;
        child.faultAccess = access;
        scheduler.threads[index + 1].state = ThreadState.faulting;
        return Result.wouldBlock;
    }

    private Result pager(uint parent, ulong operation, ulong handle, ulong address, ulong access) @nogc nothrow
    {
        uint index;
        auto result = findChild(parent, handle, index);
        if (result != Result.ok)
            return result;
        if (operation == Syscall.pagerPoll && (address || access))
            return Result.invalid;
        auto child = &children[index - bootstrapTasks];
        if (!child.faultAccess || scheduler.threads[index + 1].state != ThreadState.faulting)
            return Result.wouldBlock;
        if (operation == Syscall.pagerPoll)
        {
            completions[parent].word = child.faultAddress;
            completions[parent].replyToken = child.faultAccess;
            return Result.ok;
        }
        if (address != child.faultAddress || access != child.faultAccess)
            return Result.invalid;
        result = memory[index].commit(address, child.faultAccess, false);
        if (result == Result.ok)
        {
            child.faultAccess = 0;
            scheduler.threads[index + 1].state = ThreadState.ready;
        }
        return result;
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
            stop(index, cast(int) argument);
            return;
        }
        if (number == Syscall.processSpawn)
        {
            auto result = spawn(index, argument, word, timeout, completions[index].word);
            if (result != Result.ok)
                setError(index, result);
            return;
        }
        if (number == Syscall.processWait)
        {
            if (word || timeout)
            {
                setError(index, Result.invalid);
                return;
            }
            auto result = waitChild(index, argument, completions[index].word);
            if (result != Result.ok)
                setError(index, result);
            return;
        }
        if (number == Syscall.pagerPoll || number == Syscall.pagerResolve)
        {
            auto result = pager(index, number, argument, word, timeout);
            if (result != Result.ok)
                setError(index, result);
            return;
        }
        if (number == Syscall.capOffer || number == Syscall.capTake)
        {
            Result result;
            if (number == Syscall.capOffer)
                result = offerCapability(index, argument, word, timeout);
            else if (argument || word || timeout)
                result = Result.invalid;
            else
                result = takeCapability(index, completions[index].word);
            if (result != Result.ok)
                setError(index, result);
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

    void stop(uint index, int exitCode = 0) @nogc nothrow
    {
        stopTask(index, exitCode, true);
        if (index < bootstrapTasks)
            foreach (uint slot, ref child; children)
                if (child.parent == index + 1)
                    stopTask(slot + bootstrapTasks, -cast(int) Result.cancelled, false);
    }

    private void stopTask(uint index, int exitCode, bool active) @nogc nothrow
    {
        if (!alive(index))
            return;
        endpoint.cancel(scheduler, index + 1);
        scheduler.threads[index + 1].state = ThreadState.stopped;
        capabilities[index].clear(index < bootstrapTasks ? 0 : cast(uint) consoleCapability);
        if (index >= bootstrapTasks)
            children[index - bootstrapTasks].exitCode = exitCode;
        if (memory[index].clear(active) != Result.ok)
            cleanupFailed = true;
        if (services !is null)
            services.closeOwner(index + 1);
    }

    void stopFault(uint index) @nogc nothrow
    {
        if (alive(index))
            ++exceptions;
        stop(index, -cast(int) Result.denied);
    }

    bool alive(uint index) const @nogc nothrow
    {
        auto state = scheduler.threads[index + 1].state;
        return state != ThreadState.stopped && state != ThreadState.unused;
    }

    void beginResourceAccounting(ref PhysicalAllocator allocator) @nogc nothrow
    {
        resourceAllocator = &allocator;
        baselinePages = allocator.available;
    }

    void reapInactive(uint active) @nogc nothrow
    {
        foreach (uint index, ref frames; backing)
            if (index != active && scheduler.threads[index + 1].state == ThreadState.stopped)
            {
                if (frames.release(*resourceAllocator) != Result.ok)
                {
                    cleanupFailed = true;
                    continue;
                }
                if (index >= bootstrapTasks)
                {
                    auto child = &children[index - bootstrapTasks];
                    child.contextReclaimed = true;
                    if (!alive(child.parent - 1))
                        forgetChild(index);
                }
            }
    }

    bool hasPeer(uint active) const @nogc nothrow
    {
        foreach (uint index; 0 .. taskLimit)
            if (index != active && alive(index))
                return true;
        return false;
    }

    bool resourcesReclaimed() const @nogc nothrow
    {
        if (cleanupFailed || resourceAllocator is null || resourceAllocator.available != baselinePages)
            return false;
        foreach (index; 0 .. memory.length)
            if (alive(cast(uint) index) || (index < bootstrapTasks && memory[index].faults < 4))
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
