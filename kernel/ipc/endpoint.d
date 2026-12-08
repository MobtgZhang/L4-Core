module kernel.ipc.endpoint;

import abi.native;
import kernel.task.model;

/**
 * Synchronous rendezvous with a bounded FIFO of senders.
 *
 * The caller must serialize all operations, including timeout and cancellation.
 * Messages stay in the sending thread until a receiver accepts them. A call also
 * grants the receiver a single-use reply token; it never grants access to the
 * caller's address space. An endpoint may have only one waiting receiver.
 */
struct Endpoint
{
    uint receiver;
    uint[32] senders;
    uint count;
    uint channel = 1;

    private static bool runnable(ref Scheduler scheduler, uint id) @nogc nothrow
    {
        return id != 0 && id < scheduler.threads.length
            && (scheduler.threads[id].state == ThreadState.running
                    || scheduler.threads[id].state == ThreadState.ready);
    }

    private Result enqueue(ref Scheduler scheduler, uint senderId,
            ref const Message message, ulong deadline, bool isCall) @nogc nothrow
    {
        if (senderId == 0 || senderId >= scheduler.threads.length
                || message.length > message.words.length || receiver == senderId)
            return Result.invalid;
        if (!runnable(scheduler, senderId))
            return Result.busy;
        if (receiver == 0 && count == senders.length)
            return Result.exhausted;

        auto sender = &scheduler.threads[senderId];
        if (sender.waitingReply != 0 || (isCall && sender.replyToken != 0))
            return Result.busy;
        // Retire the token namespace instead of reusing a generation after wrap.
        if (isCall && scheduler.replySequence == uint.max)
            return Result.exhausted;

        sender.message = message;
        sender.completion = Result.ok;
        sender.deadline = deadline;
        sender.callPending = isCall;
        if (isCall)
        {
            sender.waitingReply = (cast(ulong) ++scheduler.replySequence << 32) | senderId;
            sender.replyChannel = channel;
        }

        if (receiver != 0)
        {
            auto recipient = &scheduler.threads[receiver];
            recipient.message = message;
            recipient.peer = senderId;
            recipient.completion = Result.ok;
            recipient.state = ThreadState.ready;
            recipient.deadline = 0;
            if (isCall)
            {
                recipient.replyToken = sender.waitingReply;
                sender.replyOwner = receiver;
                sender.state = ThreadState.replying;
            }
            else
                sender.deadline = 0;

            receiver = 0;
            return isCall ? Result.wouldBlock : Result.ok;
        }

        senders[count++] = senderId;
        sender.state = ThreadState.sending;
        return Result.wouldBlock;
    }

    Result send(ref Scheduler scheduler, uint sender,
            ref const Message message, ulong deadline = 0) @nogc nothrow
    {
        return enqueue(scheduler, sender, message, deadline, false);
    }

    Result call(ref Scheduler scheduler, uint sender,
            ref const Message message, ulong deadline = 0) @nogc nothrow
    {
        return enqueue(scheduler, sender, message, deadline, true);
    }

    Result receive(ref Scheduler scheduler, uint receiverId,
            ulong deadline = 0) @nogc nothrow
    {
        if (receiverId == 0 || receiverId >= scheduler.threads.length)
            return Result.invalid;
        // A server must consume its existing reply authority before accepting a call.
        if (!runnable(scheduler, receiverId) || receiver != 0
                || scheduler.threads[receiverId].replyToken != 0)
            return Result.busy;

        auto recipient = &scheduler.threads[receiverId];
        recipient.completion = Result.ok;
        if (count != 0)
        {
            uint senderId = senders[0];
            removeSender(0);
            auto sender = &scheduler.threads[senderId];
            recipient.message = sender.message;
            recipient.peer = senderId;
            if (sender.callPending)
            {
                recipient.replyToken = sender.waitingReply;
                sender.replyOwner = receiverId;
                sender.state = ThreadState.replying;
            }
            else
            {
                sender.state = ThreadState.ready;
                sender.deadline = 0;
                sender.completion = Result.ok;
            }
            return Result.ok;
        }

        receiver = receiverId;
        recipient.state = ThreadState.receiving;
        recipient.deadline = deadline;
        return Result.wouldBlock;
    }

    static Result reply(ref Scheduler scheduler, uint serverId, ulong token,
            ref const Message message) @nogc nothrow
    {
        uint callerId = cast(uint) token;
        if (!runnable(scheduler, serverId) || token == 0 || callerId == 0
                || callerId >= scheduler.threads.length || message.length > message.words.length)
            return Result.invalid;

        auto server = &scheduler.threads[serverId];
        auto caller = &scheduler.threads[callerId];
        // Check both ends: guessing a token does not grant reply authority.
        if (server.replyToken != token || caller.waitingReply != token
                || caller.replyOwner != serverId || caller.state != ThreadState.replying)
            return Result.stale;

        caller.message = message;
        caller.peer = serverId;
        caller.waitingReply = 0;
        caller.replyOwner = 0;
        caller.replyChannel = 0;
        caller.callPending = false;
        caller.deadline = 0;
        caller.completion = Result.ok;
        caller.state = ThreadState.ready;
        server.replyToken = 0;
        return Result.ok;
    }

    private void removeSender(uint index) @nogc nothrow
    {
        for (uint next = index + 1; next < count; ++next)
            senders[next - 1] = senders[next];
        --count;
    }

    private static void wakeCancelled(ref Scheduler scheduler, uint id) @nogc nothrow
    {
        auto thread = &scheduler.threads[id];
        if (thread.replyOwner != 0
                && scheduler.threads[thread.replyOwner].replyToken == thread.waitingReply)
            scheduler.threads[thread.replyOwner].replyToken = 0;

        thread.waitingReply = 0;
        thread.replyOwner = 0;
        thread.replyChannel = 0;
        thread.callPending = false;
        thread.deadline = 0;
        thread.completion = Result.cancelled;
        thread.message.label = cast(uint) Result.cancelled;
        thread.state = ThreadState.ready;
    }

    void expire(ref Scheduler scheduler, ulong now) @nogc nothrow
    {
        for (uint index; index < count;)
        {
            auto thread = &scheduler.threads[senders[index]];
            if (thread.deadline != 0 && thread.deadline <= now)
            {
                wakeCancelled(scheduler, senders[index]);
                removeSender(index);
            }
            else
                ++index;
        }
        if (receiver != 0 && scheduler.threads[receiver].deadline != 0
                && scheduler.threads[receiver].deadline <= now)
        {
            wakeCancelled(scheduler, receiver);
            receiver = 0;
        }
        // A call's deadline covers both the send phase and the reply phase.
        for (uint id = 1; id < scheduler.threads.length; ++id)
        {
            auto thread = &scheduler.threads[id];
            if (thread.state == ThreadState.replying && thread.replyChannel == channel && thread.deadline != 0
                    && thread.deadline <= now)
                wakeCancelled(scheduler, id);
        }
    }

    void cancel(ref Scheduler scheduler, uint id) @nogc nothrow
    {
        if (receiver == id)
            receiver = 0;
        for (uint index; index < count;)
        {
            if (senders[index] == id)
                removeSender(index);
            else
                ++index;
        }
        // Server exit cancels clients rather than leaving them blocked forever.
        for (uint client = 1; client < scheduler.threads.length; ++client)
        {
            if (scheduler.threads[client].state == ThreadState.replying
                    && scheduler.threads[client].replyOwner == id)
                wakeCancelled(scheduler, client);
        }
        if (id == 0 || id >= scheduler.threads.length)
            return;
        auto thread = &scheduler.threads[id];
        if (thread.replyOwner != 0
                && scheduler.threads[thread.replyOwner].replyToken == thread.waitingReply)
            scheduler.threads[thread.replyOwner].replyToken = 0;
        thread.waitingReply = 0;
        thread.replyOwner = 0;
        thread.replyChannel = 0;
        thread.replyToken = 0;
        thread.callPending = false;
    }

    void close(ref Scheduler scheduler) @nogc nothrow
    {
        foreach (sender; senders[0 .. count])
            wakeCancelled(scheduler, sender);
        if (receiver)
            wakeCancelled(scheduler, receiver);
        foreach (uint id; 1 .. scheduler.threads.length)
            if (scheduler.threads[id].state == ThreadState.replying
                    && scheduler.threads[id].replyChannel == channel)
                wakeCancelled(scheduler, id);
        receiver = count = 0;
    }
}
