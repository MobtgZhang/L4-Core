module kernel.task.model;
import abi.native;

enum ThreadState : ubyte
{
    unused,
    ready,
    running,
    sending,
    receiving,
    replying,
    faulting,
    stopped,
    pagerWaiting,
    childWaiting,
    irqWaiting
}

struct Thread
{
    ulong id, task, deadline, peer;
    ulong affinity = ulong.max;
    uint lastCpu = uint.max;
    ThreadState state;
    ubyte priority;
    Message message;
    ulong replyToken;
    ulong waitingReply;
    uint replyOwner;
    uint replyChannel;
    bool callPending;
    Result completion;
}

struct Scheduler
{
    Thread[32] threads;
    uint cursor;
    uint replySequence;
    Result create(ulong task, ubyte priority, out uint id) @nogc nothrow
    {
        id = 0;
        if (!task)
            return Result.invalid;
        for (uint i = 1; i < threads.length; ++i)
            if (threads[i].state == ThreadState.unused)
            {
                threads[i] = Thread.init;
                threads[i].id = i;
                threads[i].task = task;
                threads[i].priority = priority;
                threads[i].state = ThreadState.ready;
                id = i;
                return Result.ok;
            }
        return Result.exhausted;
    }

    uint next(uint cpu = 0) @nogc nothrow
    {
        uint chosen;
        for (uint n = 1; n <= threads.length; ++n)
        {
            uint i = (cursor + n) % cast(uint) threads.length;
            if (threads[i].state == ThreadState.ready && (threads[i].affinity & (1UL << cpu))
                    && (!chosen || threads[i].priority > threads[chosen].priority))
                chosen = i;
        }
        if (chosen)
        {
            cursor = chosen;
            threads[chosen].state = ThreadState.running;
        }
        return chosen;
    }

    void yield_(uint id) @nogc nothrow
    {
        if (id < threads.length && threads[id].state == ThreadState.running)
            threads[id].state = ThreadState.ready;
    }
}
