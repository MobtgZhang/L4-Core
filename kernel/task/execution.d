module kernel.task.execution;

import abi.native;
import kernel.capability.space;
import kernel.ipc.endpoint;
import kernel.task.model;
import kernel.memory.space;
import kernel.memory.physical : PhysicalAllocator;
import kernel.memory.direct : ramAddress;
import kernel.main : panic;
import kernel.task.services;
import kernel.task.backing : ContextFrames;
import kernel.task.image : stageUserImage;
import kernel.task.dispatch : userDispatch;

/// Register-independent return values, translated to CPU registers by arch/.
struct Completion
{
    ulong result;
    ulong word;
    ulong replyToken;
}

/// Kernel entries serialize access to execution policy. Register frames live in arch/.
struct Execution
{
    enum bootstrapTasks = 2;
    enum taskLimit = 4;
    alias CreateContext = Result function(ref PhysicalAllocator, uint) @nogc nothrow;
    alias SetStorageIrq = void function(bool) @nogc nothrow;

    private enum uint storageIrqOwner = 1;
    private SetStorageIrq setStorageIrq;
    private ulong storageIrqDeadline;
    private bool storageIrqArmed, storageIrqPending;

    private struct Child
    {
        uint generation = 1;
        uint parent;
        uint pager;
        int exitCode;
        bool contextReclaimed;
        ulong faultAddress, faultToken;
        uint faultAccess;
        ulong offeredCapability;
        uint offeredRights;
    }

    Scheduler scheduler;
    CapabilitySpace[taskLimit] capabilities;
    Endpoint endpoint;
    private struct ServiceEndpoint
    {
        Endpoint queue;
        ulong root;
        uint owner;
    }

    private ServiceEndpoint[8] serviceEndpoints;
    Completion[taskLimit] completions;
    bool[taskLimit] pending;
    bool[taskLimit] blocked;
    private ulong[taskLimit] ipcOutput;
    bool[taskLimit] onCpu;
    UserMemory[taskLimit] memory;
    ContextFrames[taskLimit] backing;
    private Child[taskLimit - bootstrapTasks] children;
    private struct FaultWait
    {
        ulong child, deadline;
    }

    private FaultWait[taskLimit] faultWaits;
    private FaultWait[taskLimit] childWaits;
    private struct FrameSnapshot
    {
        ulong physical, selector;
        uint owner;
    }

    private FrameSnapshot[16] snapshots;
    private struct FrameMapping
    {
        ulong address, selector;
    }

    private FrameMapping[UserMemory.sharedFrameLimit][taskLimit] sharedFrames;
    private ulong nextFaultToken;
    KernelServices* services;
    private PhysicalAllocator* resourceAllocator;
    private CreateContext buildContext;
    private ulong baselinePages;
    private bool cleanupFailed;
    ulong ticks;
    ulong onlineCpus = 1;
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
        if (services !is null && services.hasRootVolume())
        {
            ulong selector;
            auto result = capabilities[1].createAt(cast(uint) bootstrapRootVolumeCapability,
                1, ObjectKind.blockVolume, Rights.read | Rights.grant | Rights.control, selector);
            if (result != Result.ok)
                return result;
        }
        scheduler.threads[1].state = ThreadState.running;
        scheduler.cursor = 1;
        return Result.ok;
    }

    static bool handles(ulong number) @nogc nothrow
    {
        return number <= Syscall.max;
    }

    Result installStorageIrq(SetStorageIrq configure) @nogc nothrow
    {
        if (configure is null || setStorageIrq !is null)
            return Result.invalid;
        ulong selector;
        auto result = capabilities[storageIrqOwner].createAt(cast(uint) bootstrapStorageIrqCapability,
            1, ObjectKind.irq, Rights.read | Rights.control, selector);
        if (result == Result.ok)
            setStorageIrq = configure;
        return result;
    }

    private void reapStorageIrq(uint owner) @nogc nothrow
    {
        if (owner != storageIrqOwner || setStorageIrq is null)
            return;
        CapabilitySpace.Slot* slot;
        if (capabilities[owner].lookup(bootstrapStorageIrqCapability, Rights.control, slot) == Result.ok)
            return;
        setStorageIrq(false);
        setStorageIrq = null;
        storageIrqDeadline = 0;
        storageIrqArmed = storageIrqPending = false;
    }

    void deliverStorageIrq() @nogc nothrow
    {
        if (!storageIrqArmed)
            return;
        storageIrqArmed = false;
        setStorageIrq(false);
        auto thread = &scheduler.threads[storageIrqOwner + 1];
        if (thread.state == ThreadState.irqWaiting)
        {
            storageIrqDeadline = 0;
            thread.state = ThreadState.ready;
        }
        else
            storageIrqPending = true;
    }

    private Result storageIrq(uint owner, ulong operation, ulong selector, ulong duration, ulong reserved)
        @nogc nothrow
    {
        bool rearm = operation == Syscall.irqRearm;
        if (reserved || (rearm && duration) || duration > ulong.max - ticks)
            return Result.invalid;
        CapabilitySpace.Slot* slot;
        auto result = capabilities[owner].lookup(selector, rearm ? Rights.control : Rights.read, slot);
        if (result != Result.ok)
            return result;
        if (slot.kind != ObjectKind.irq || owner != storageIrqOwner || setStorageIrq is null)
            return Result.denied;
        if (rearm)
        {
            if (storageIrqArmed || storageIrqPending)
                return Result.busy;
            storageIrqArmed = true;
            setStorageIrq(true);
        }
        else if (storageIrqPending)
            storageIrqPending = false;
        else
        {
            if (!duration || !storageIrqArmed)
                return Result.wouldBlock;
            storageIrqDeadline = ticks + duration;
            scheduler.threads[owner + 1].state = ThreadState.irqWaiting;
        }
        return Result.ok;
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
                child.pager = parent + 1;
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
        auto result = lookupChild(handle, index);
        if (result != Result.ok)
            return result;
        return children[index - bootstrapTasks].parent == parent + 1 ? Result.ok : Result.denied;
    }

    private Result lookupChild(ulong handle, out uint index) @nogc nothrow
    {
        uint threadId = cast(uint) handle;
        if (threadId <= bootstrapTasks || threadId > taskLimit)
            return Result.stale;
        index = threadId - 1;
        auto child = &children[index - bootstrapTasks];
        if (!child.parent || child.generation != cast(uint)(handle >> 32))
            return Result.stale;
        return Result.ok;
    }

    private ulong childHandle(uint index) const @nogc nothrow
    {
        return (cast(ulong) children[index - bootstrapTasks].generation << 32) | (index + 1);
    }

    private Result bindPager(uint parent, ulong handle, ulong pagerHandle) @nogc nothrow
    {
        uint index;
        auto result = findChild(parent, handle, index);
        if (result != Result.ok)
            return result;
        if (!alive(index))
            return Result.stale;
        if (scheduler.threads[index + 1].state == ThreadState.faulting)
            return Result.busy;

        uint handler = parent;
        if (pagerHandle)
        {
            result = findChild(parent, pagerHandle, handler);
            if (result != Result.ok)
                return result;
            if (!alive(handler))
                return Result.stale;
            for (uint ancestor = handler; ancestor >= bootstrapTasks;
                    ancestor = children[ancestor - bootstrapTasks].pager - 1)
                if (ancestor == index)
                    return Result.invalid;
        }
        auto child = &children[index - bootstrapTasks];
        uint previous = child.pager - 1;
        if (previous != handler && faultWaits[previous].child == handle)
            wakePager(previous, Completion(cast(ulong)-cast(long) Result.cancelled, 0, 0));
        child.pager = handler + 1;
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

    private Result createEndpoint(uint owner, ulong factory, out ulong selector) @nogc nothrow
    {
        CapabilitySpace.Slot* authority;
        auto result = capabilities[owner].lookup(factory, Rights.control, authority);
        if (result != Result.ok)
            return result;
        if (authority.kind != ObjectKind.factory || authority.object != 1)
            return Result.denied;
        foreach (uint index, ref service; serviceEndpoints)
            if (!service.root)
            {
                uint channel = index + 2;
                result = capabilities[owner].create(channel, ObjectKind.endpoint,
                    Rights.read | Rights.write | Rights.grant | Rights.control, selector);
                if (result == Result.ok)
                {
                    service = ServiceEndpoint.init;
                    service.queue.channel = channel;
                    service.root = selector;
                    service.owner = owner;
                }
                return result;
            }
        return Result.exhausted;
    }

    private void reapEndpoints(uint owner) @nogc nothrow
    {
        foreach (ref service; serviceEndpoints)
            if (service.root && service.owner == owner)
            {
                CapabilitySpace.Slot* slot;
                if (capabilities[owner].lookup(service.root, 0, slot) == Result.stale)
                {
                    service.queue.close(scheduler);
                    service = ServiceEndpoint.init;
                }
            }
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
        if (nextFaultToken == ulong.max)
            return Result.exhausted;
        auto child = &children[index - bootstrapTasks];
        child.faultAddress = address & ~4095UL;
        child.faultAccess = access;
        child.faultToken = ++nextFaultToken;
        scheduler.threads[index + 1].state = ThreadState.faulting;
        uint handler = child.pager - 1;
        if (scheduler.threads[handler + 1].state == ThreadState.pagerWaiting
                && (!faultWaits[handler].child || faultWaits[handler].child == childHandle(index)))
            wakePager(handler, Completion(access, child.faultAddress, child.faultToken));
        return Result.wouldBlock;
    }

    private void wakePager(uint parent, Completion completion) @nogc nothrow
    {
        faultWaits[parent] = FaultWait.init;
        completions[parent] = completion;
        scheduler.threads[parent + 1].state = ThreadState.ready;
    }

    private Result snapshotPage(uint owner, ulong address, out ulong selector) @nogc nothrow
    {
        if (address % 4096)
            return Result.invalid;
        foreach (uint index, ref snapshot; snapshots)
            if (!snapshot.physical)
            {
                ulong physical;
                auto result = memory[owner].allocateFrameRange(1, physical);
                if (result != Result.ok)
                    return result;
                result = memory[owner].copyIn(address, (cast(ubyte*) ramAddress(physical))[0 .. 4096]);
                if (result == Result.ok)
                    result = capabilities[owner].create(index + 1, ObjectKind.frame,
                        Rights.read | Rights.grant | Rights.control, selector);
                if (result == Result.ok)
                    snapshot = FrameSnapshot(physical, selector, owner);
                else if (resourceAllocator.release(physical, 1) != Result.ok)
                    cleanupFailed = true;
                return result;
            }
        return Result.exhausted;
    }

    private Result resolveFrame(uint task, ulong selector, out ulong physical) @nogc nothrow
    {
        CapabilitySpace.Slot* slot;
        auto result = capabilities[task].lookup(selector, Rights.read, slot);
        if (result != Result.ok)
            return result;
        if (slot.kind != ObjectKind.frame || !slot.object || slot.object > snapshots.length)
            return Result.invalid;
        physical = snapshots[slot.object - 1].physical;
        return physical ? Result.ok : Result.stale;
    }

    private Result mapFrame(uint task, ulong selector, out ulong address) @nogc nothrow
    {
        ulong physical;
        auto result = resolveFrame(task, selector, physical);
        if (result != Result.ok)
            return result;
        foreach (uint index, ref mapping; sharedFrames[task])
            if (!mapping.address)
            {
                result = memory[task].mapSharedFrame(index, physical, address);
                if (result == Result.ok)
                    mapping = FrameMapping(address, selector);
                return result;
            }
        return Result.exhausted;
    }

    private void removeFrameMapping(uint task, ref FrameMapping mapping) @nogc nothrow
    {
        if (memory[task].unmapSharedFrame(mapping.address) != Result.ok)
            panic("shared frame mapping missing");
        mapping = FrameMapping.init;
    }

    private Result unmapFrame(uint task, ulong address) @nogc nothrow
    {
        if (!address || (address & 4095))
            return Result.invalid;
        foreach (ref mapping; sharedFrames[task])
            if (mapping.address == address)
            {
                if (onCpu[task])
                    userDispatch.quiesce(task, scheduler.threads[task + 1].lastCpu);
                removeFrameMapping(task, mapping);
                return Result.ok;
            }
        return Result.notFound;
    }

    private void reapSnapshots(uint owner) @nogc nothrow
    {
        bool[UserMemory.sharedFrameLimit][taskLimit] staleMappings;
        ulong targets;
        foreach (uint task, ref mappings; sharedFrames)
            foreach (uint index, ref mapping; mappings)
                if (mapping.address)
                {
                    CapabilitySpace.Slot* slot;
                    if (capabilities[task].lookup(mapping.selector, Rights.read, slot) != Result.ok)
                    {
                        staleMappings[task][index] = true;
                        if (onCpu[task])
                            targets |= userDispatch.ownerMask(task, scheduler.threads[task + 1].lastCpu);
                    }
                }
        if (targets)
            userDispatch.quiesceMany(targets);
        foreach (uint task, ref mappings; sharedFrames)
            foreach (uint index, ref mapping; mappings)
                if (staleMappings[task][index])
                    removeFrameMapping(task, mapping);
        foreach (ref snapshot; snapshots)
            if (snapshot.physical && snapshot.owner == owner)
            {
                CapabilitySpace.Slot* slot;
                if (capabilities[owner].lookup(snapshot.selector, 0, slot) == Result.stale)
                {
                    if (resourceAllocator.release(snapshot.physical, 1) != Result.ok)
                        cleanupFailed = true;
                    snapshot = FrameSnapshot.init;
                }
            }
    }

    private Result pager(uint handler, ulong operation, ulong handle, ulong first, ulong second) @nogc nothrow
    {
        bool supplying = operation == Syscall.pagerSupply || operation == Syscall.pagerSupplyFrame;
        bool rejecting = operation == Syscall.pagerReject;
        bool tokenReply = supplying || rejecting;
        if (rejecting && second)
            return Result.invalid;
        uint index;
        if (handle)
        {
            auto result = lookupChild(handle, index);
            if (result != Result.ok)
                return result;
            if (children[index - bootstrapTasks].pager != handler + 1)
                return Result.denied;
        }
        else
        {
            if (operation != Syscall.pagerWait && !tokenReply)
                return Result.invalid;
            foreach (uint slot, ref client; children)
                if (client.parent && client.pager == handler + 1 && client.faultAccess
                        && scheduler.threads[slot + bootstrapTasks + 1].state == ThreadState.faulting
                        && (operation == Syscall.pagerWait || client.faultToken == first))
                {
                    index = slot + bootstrapTasks;
                    break;
                }
            if (!index && tokenReply)
                return Result.stale;
        }
        if ((operation == Syscall.pagerPoll && (first || second))
                || (operation == Syscall.pagerWait && second))
            return Result.invalid;
        auto child = index ? &children[index - bootstrapTasks] : null;
        bool waiting = child !is null && child.faultAccess
            && scheduler.threads[index + 1].state == ThreadState.faulting;
        if (operation == Syscall.pagerWait)
        {
            if (index && !alive(index))
                return Result.stale;
            if (waiting)
                completions[handler] = Completion(child.faultAccess, child.faultAddress, child.faultToken);
            else
            {
                if (first > ulong.max - ticks)
                    return Result.overflow;
                faultWaits[handler] = FaultWait(handle, first ? ticks + first : 0);
                scheduler.threads[handler + 1].state = ThreadState.pagerWaiting;
            }
            return Result.ok;
        }
        if (tokenReply && (!waiting || first != child.faultToken))
            return Result.stale;
        if (!waiting)
            return Result.wouldBlock;
        if (rejecting)
        {
            stopTask(index, -cast(int) Result.denied, false);
            return Result.ok;
        }
        if (operation == Syscall.pagerPoll)
        {
            completions[handler].word = child.faultAddress;
            completions[handler].replyToken = child.faultAccess;
            return Result.ok;
        }
        if (operation == Syscall.pagerResolve && (first != child.faultAddress || second != child.faultAccess))
            return Result.invalid;
        bool copy = operation == Syscall.pagerSupply && second;
        if (copy && second % 4096)
            return Result.invalid;
        const(ubyte)[] snapshot;
        if (operation == Syscall.pagerSupplyFrame)
        {
            ulong physical;
            auto result = resolveFrame(handler, second, physical);
            if (result != Result.ok)
                return result;
            snapshot = (cast(const(ubyte)*) ramAddress(physical))[0 .. 4096];
        }
        auto result = memory[index].commit(child.faultAddress, child.faultAccess, false,
            copy ? &memory[handler] : null, copy ? second : 0, snapshot);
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

    void invoke(uint index, uint cpu, ulong number, ulong argument, ulong word, ulong timeout) @nogc nothrow
    {
        uint threadId = index + 1;
        completions[index] = Completion.init;
        pending[index] = true;
        blocked[index] = false;
        ipcOutput[index] = 0;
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
            if (timeout || word > ulong.max - ticks)
            {
                setError(index, Result.invalid);
                return;
            }
            auto result = waitChild(index, argument, completions[index].word);
            if (result == Result.wouldBlock && word)
            {
                childWaits[index] = FaultWait(argument, ticks + word);
                scheduler.threads[threadId].state = ThreadState.childWaiting;
                return;
            }
            if (result != Result.ok)
                setError(index, result);
            return;
        }
        if (number == Syscall.processCancel)
        {
            if (word || timeout)
            {
                setError(index, Result.invalid);
                return;
            }
            uint childIndex;
            auto result = findChild(index, argument, childIndex);
            if (result == Result.ok && !alive(childIndex))
                result = Result.stale;
            if (result == Result.ok)
                stopTask(childIndex, -cast(int) Result.cancelled, false);
            else
                setError(index, result);
            return;
        }
        if (number == Syscall.pagerBind)
        {
            auto result = timeout ? Result.invalid : bindPager(index, argument, word);
            if (result != Result.ok)
                setError(index, result);
            return;
        }
        if (number == Syscall.irqWait || number == Syscall.irqRearm)
        {
            auto result = storageIrq(index, number, argument, word, timeout);
            if (result != Result.ok)
                setError(index, result);
            return;
        }
        if (number == Syscall.cpuAffinity)
        {
            if (word || timeout || (argument & ~onlineCpus))
                setError(index, Result.invalid);
            else
            {
                if (argument)
                    scheduler.threads[threadId].affinity = argument;
                completions[index] = Completion(0, cpu, onlineCpus);
            }
            return;
        }
        if (number == Syscall.pagerPoll || number == Syscall.pagerResolve
                || number == Syscall.pagerWait || number == Syscall.pagerSupply
                || number == Syscall.pagerSupplyFrame || number == Syscall.pagerReject)
        {
            auto result = pager(index, number, argument, word, timeout);
            if (result != Result.ok)
                setError(index, result);
            return;
        }
        if (number == Syscall.frameSnapshot)
        {
            auto result = word || timeout ? Result.invalid : snapshotPage(index, argument, completions[index].word);
            if (result != Result.ok)
                setError(index, result);
            return;
        }
        if (number == Syscall.frameMap || number == Syscall.frameUnmap)
        {
            if (word || timeout)
            {
                setError(index, Result.invalid);
                return;
            }
            auto result = number == Syscall.frameMap ? mapFrame(index, argument, completions[index].word)
                : unmapFrame(index, argument);
            if (result != Result.ok)
                setError(index, result);
            return;
        }
        if (number == Syscall.endpointCreate)
        {
            auto result = word || timeout ? Result.invalid : createEndpoint(index, argument, completions[index].word);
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
        if (number == Syscall.write || (number >= Syscall.memoryReserve && number < Syscall.ipcSendMessage)
                || number == Syscall.blockSectors || number == Syscall.blockRead)
        {
            long result = services is null ? -cast(long) Result.unsupported
                : services.invoke(index + 1, memory[index], capabilities[index], number, argument, word, timeout);
            completions[index].result = cast(ulong) result;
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
            else
            {
                reapSnapshots(index);
                reapEndpoints(index);
                reapStorageIrq(index);
            }
            return;
        }

        auto result = invokeIpc(index, cast(Syscall) number, argument, word, timeout);
        if (result == Result.wouldBlock)
            blocked[index] = true;
        else if (result != Result.ok)
            setError(index, result);
    }

    private Result invokeIpc(uint index, Syscall operation, ulong argument, ulong word, ulong timeout) @nogc nothrow
    {
        uint threadId = index + 1;
        bool extended = operation >= Syscall.ipcSendMessage;
        if (extended)
            operation = cast(Syscall)(operation - Syscall.ipcSendMessage + Syscall.ipcSend);

        Endpoint* queue;
        if (operation != Syscall.ipcReply)
        {
            CapabilitySpace.Slot* capability;
            uint rights = operation == Syscall.ipcReceive ? Rights.read : Rights.write;
            auto result = capabilities[index].lookup(argument, rights, capability);
            if (result != Result.ok)
                return result;
            if (capability.kind != ObjectKind.endpoint)
                return Result.invalid;
            if (capability.object == 1)
                queue = &endpoint;
            else if (capability.object >= 2 && capability.object - 2 < serviceEndpoints.length
                    && serviceEndpoints[capability.object - 2].root)
                queue = &serviceEndpoints[capability.object - 2].queue;
            else
                return Result.stale;
        }

        if (operation == Syscall.ipcReply && extended && timeout)
            return Result.invalid;
        if (operation != Syscall.ipcReply && timeout > ulong.max - ticks)
            return Result.overflow;
        ulong deadline = timeout == 0 ? 0 : ticks + timeout;
        Message message;
        ulong destination;
        if (!extended)
        {
            message.length = 1;
            message.words[0] = word;
        }
        else
        {
            if (!word || word % Message.alignof)
                return Result.invalid;
            if (operation != Syscall.ipcReceive)
            {
                auto result = memory[index].copyIn(word, (cast(ubyte*) &message)[0 .. Message.sizeof]);
                if (result != Result.ok)
                    return result;
                if (message.length > message.words.length)
                    return Result.invalid;
                message.words[message.length .. $] = 0;
            }
            if (operation == Syscall.ipcReceive || operation == Syscall.ipcCall)
            {
                auto result = memory[index].validate(word, Message.sizeof, MemoryAccess.write);
                if (result != Result.ok)
                    return result;
                destination = word;
            }
        }
        Result result;
        switch (operation) with (Syscall)
        {
        case ipcSend:
            result = queue.send(scheduler, threadId, message, deadline);
            if (result == Result.ok || result == Result.wouldBlock)
                ++sends;
            break;
        case ipcCall:
            result = queue.call(scheduler, threadId, message, deadline);
            if (result == Result.wouldBlock)
                ++calls;
            break;
        case ipcReceive:
            result = queue.receive(scheduler, threadId, deadline);
            if (result == Result.ok || result == Result.wouldBlock)
                ++receives;
            break;
        case ipcReply:
            result = Endpoint.reply(scheduler, threadId, argument, message);
            if (result == Result.ok)
                ++replies;
            break;
        default:
            return Result.unsupported;
        }
        if (result == Result.wouldBlock)
            ipcOutput[index] = destination;
        else if (result == Result.ok && operation == Syscall.ipcReceive)
            result = finishIpc(index, destination);
        return result;
    }

    private Result finishIpc(uint index, ulong destination) @nogc nothrow
    {
        auto thread = &scheduler.threads[index + 1];
        if (destination)
        {
            auto result = memory[index].copyOut(destination,
                    (cast(const(ubyte)*) &thread.message)[0 .. Message.sizeof]);
            if (result != Result.ok)
                return result;
        }
        completions[index].word = thread.message.words[0];
        completions[index].replyToken = thread.replyToken;
        return Result.ok;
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
        if (storageIrqDeadline && storageIrqDeadline <= ticks)
        {
            storageIrqDeadline = 0;
            setError(storageIrqOwner, Result.cancelled);
            scheduler.threads[storageIrqOwner + 1].state = ThreadState.ready;
        }
        foreach (ref service; serviceEndpoints)
            if (service.root)
                service.queue.expire(scheduler, ticks);
        foreach (uint handler, ref wait; faultWaits)
            if (wait.deadline && wait.deadline <= ticks)
                wakePager(handler, Completion(cast(ulong)-cast(long) Result.cancelled, 0, 0));
        foreach (uint parent, ref wait; childWaits)
            if (wait.deadline && wait.deadline <= ticks)
            {
                wait = FaultWait.init;
                setError(parent, Result.cancelled);
                scheduler.threads[parent + 1].state = ThreadState.ready;
            }
    }

    void stop(uint index, int exitCode = 0) @nogc nothrow
    {
        stopTask(index, exitCode, true);
    }

    private void stopTask(uint index, int exitCode, bool active) @nogc nothrow
    {
        if (!alive(index))
            return;
        if (onCpu[index])
            userDispatch.quiesce(index, scheduler.threads[index + 1].lastCpu);
        endpoint.cancel(scheduler, index + 1);
        foreach (ref service; serviceEndpoints)
            if (service.root)
                service.queue.cancel(scheduler, index + 1);
        scheduler.threads[index + 1].state = ThreadState.stopped;
        capabilities[index].clear(index < bootstrapTasks ? 0 : cast(uint) consoleCapability);
        reapSnapshots(index);
        reapEndpoints(index);
        reapStorageIrq(index);
        faultWaits[index] = FaultWait.init;
        childWaits[index] = FaultWait.init;
        if (index >= bootstrapTasks)
        {
            auto child = &children[index - bootstrapTasks];
            child.exitCode = exitCode;
            child.faultAccess = 0;
            uint handler = child.pager - 1;
            if (faultWaits[handler].child == childHandle(index))
                wakePager(handler, Completion(cast(ulong)-cast(long) Result.cancelled, 0, 0));
        }
        if (!onCpu[index] && memory[index].clear(active) != Result.ok)
            cleanupFailed = true;
        if (services !is null)
            services.closeOwner(index + 1);
        foreach (uint slot, ref client; children)
            if (client.parent && (client.pager == index + 1 || client.parent == index + 1))
                stopTask(slot + bootstrapTasks, -cast(int) Result.cancelled, false);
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
            if (index != active && !onCpu[index] && scheduler.threads[index + 1].state == ThreadState.stopped)
            {
                if (memory[index].clear(false) != Result.ok || frames.release(*resourceAllocator) != Result.ok)
                {
                    cleanupFailed = true;
                    continue;
                }
                if (index >= bootstrapTasks)
                {
                    auto child = &children[index - bootstrapTasks];
                    child.contextReclaimed = true;
                    uint parent = child.parent - 1;
                    if (!alive(parent))
                        forgetChild(index);
                    else if (childWaits[parent].child == childHandle(index))
                    {
                        childWaits[parent] = FaultWait.init;
                        completions[parent].word = cast(ulong) cast(long) child.exitCode;
                        forgetChild(index);
                        scheduler.threads[parent + 1].state = ThreadState.ready;
                    }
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
    uint next(uint previous, uint cpu) @nogc nothrow
    {
        scheduler.yield_(previous + 1);
        uint threadId = scheduler.next(cpu);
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
            auto result = thread.completion;
            if (result == Result.ok)
                result = finishIpc(index, ipcOutput[index]);
            if (result == Result.cancelled)
                ++timeouts;
            completions[index].result = cast(ulong)-cast(long) result;
            ipcOutput[index] = 0;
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
