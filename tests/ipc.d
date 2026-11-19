module tests.ipc;

import abi.native;
import kernel.ipc.endpoint;
import kernel.task.model;

uint ipcContracts(void function(const(char)[]) @nogc nothrow report) @nogc nothrow
{
    uint failures;
    void check(bool condition, const(char)[] message) @nogc nothrow
    {
        if (!condition)
        {
            ++failures;
            report(message);
        }
    }

    Scheduler scheduler;
    uint client, server, attacker;
    scheduler.create(1, 8, client);
    scheduler.create(2, 8, server);
    scheduler.create(3, 8, attacker);
    Endpoint endpoint;
    Message request, response;
    request.length = response.length = 1;
    request.words[0] = 1234;
    response.words[0] = 5678;
    check(endpoint.call(scheduler, client, request, 10) == Result.wouldBlock,
            "FAIL call send phase blocks");
    check(endpoint.receive(scheduler, server) == Result.ok
            && scheduler.threads[client].state == ThreadState.replying
            && scheduler.threads[server].message.words[0] == 1234,
            "FAIL call grants reply phase");
    ulong token = scheduler.threads[server].replyToken;
    check(endpoint.reply(scheduler, attacker, token, response) == Result.stale
            && scheduler.threads[client].state == ThreadState.replying,
            "FAIL guessed reply token lacks owner authority");
    check(endpoint.receive(scheduler, server) == Result.busy,
            "FAIL server cannot overwrite outstanding reply authority");
    check(endpoint.reply(scheduler, server, token, response) == Result.ok
            && scheduler.threads[client].state == ThreadState.ready
            && scheduler.threads[client].message.words[0] == 5678,
            "FAIL call response wakes client");
    check(endpoint.reply(scheduler, server, token, response) == Result.stale,
            "FAIL reply token replay");

    check(endpoint.receive(scheduler, server, 10) == Result.wouldBlock,
            "FAIL receive before call blocks");
    check(endpoint.call(scheduler, client, request, 10) == Result.wouldBlock
            && endpoint.receiver == 0 && scheduler.threads[client].state == ThreadState.replying,
            "FAIL call immediate rendezvous");
    token = scheduler.threads[server].replyToken;
    endpoint.expire(scheduler, 9);
    check(scheduler.threads[client].state == ThreadState.replying,
            "FAIL deadline expires too early");
    endpoint.expire(scheduler, 10);
    check(scheduler.threads[client].completion == Result.cancelled
            && scheduler.threads[client].state == ThreadState.ready
            && scheduler.threads[server].replyToken == 0,
            "FAIL reply timeout clears both authorities");
    check(endpoint.reply(scheduler, server, token, response) == Result.stale,
            "FAIL delayed reply after timeout");

    endpoint.call(scheduler, client, request, 20);
    endpoint.expire(scheduler, 20);
    check(endpoint.count == 0 && scheduler.threads[client].waitingReply == 0,
            "FAIL call send timeout clears queue and token");
    endpoint.receive(scheduler, server, 30);
    endpoint.expire(scheduler, 30);
    check(endpoint.receiver == 0 && scheduler.threads[server].completion == Result.cancelled,
            "FAIL receive timeout clears receiver");

    endpoint.call(scheduler, client, request);
    endpoint.receive(scheduler, server);
    endpoint.cancel(scheduler, server);
    check(scheduler.threads[client].state == ThreadState.ready
            && scheduler.threads[client].completion == Result.cancelled
            && scheduler.threads[server].replyToken == 0,
            "FAIL server cancellation wakes caller");
    endpoint.call(scheduler, client, request);
    endpoint.receive(scheduler, server);
    endpoint.cancel(scheduler, client);
    scheduler.threads[client].state = ThreadState.stopped;
    check(scheduler.threads[server].replyToken == 0,
            "FAIL client cancellation invalidates server reply token");

    scheduler.threads[client].state = ThreadState.ready;
    endpoint.sequence = uint.max;
    check(endpoint.call(scheduler, client, request) == Result.exhausted
            && scheduler.threads[client].state == ThreadState.ready,
            "FAIL exhausted reply namespace retires without mutating thread");
    if (failures == 0)
        report("PASS IPC call reply authority timeout and cancellation contracts");
    return failures;
}
