module tests.userspace.main;

import abi.native;
import runtime.native.syscall;
import core.volatile : volatileLoad, volatileStore;

// Both initial tasks receive a capability for the same endpoint in slot 1.
enum ulong endpoint = 0x1_0000_0001UL;

private void require(bool condition) @nogc nothrow
{
    if (condition)
        return;
    write("FAIL userspace assertion\n");
    invoke(Syscall.exit_);
    while (true)
    {
    }
}

private void busy(uint iterations) @nogc nothrow
{
    // Keep work observable so the test exercises timer preemption, not just yield.
    uint remaining = iterations;
    while (volatileLoad(&remaining) != 0)
        volatileStore(&remaining, volatileLoad(&remaining) - 1);
}

private void client() @nogc nothrow
{
    require(invoke(Syscall.ipcSend, 0, 0).result == -cast(long) Result.stale);
    auto child = invoke(Syscall.capDerive, endpoint, Rights.read);
    require(child.result > 0);
    require(invoke(Syscall.ipcSend, child.result, 0).result == -cast(long) Result.denied);

    auto response = invoke(Syscall.ipcCall, endpoint, 0x1234);
    require(response.result == 0 && response.word == 0x5678);
    require(invoke(Syscall.ipcSend, endpoint, 0xbeef).result == 0);
    // The server stays runnable but does not receive this message. Timer expiry
    // must remove the queued sender and return cancellation to this client.
    require(invoke(Syscall.ipcSend, endpoint, 0xdead, 2).result == -cast(long) Result.cancelled);
    require(invoke(Syscall.capRevoke, endpoint).result == 0);
    require(invoke(Syscall.ipcSend, endpoint, 0).result == -cast(long) Result.stale);
    write("PASS userspace client checked IPC and capability errors\n");
}

private void server() @nogc nothrow
{
    auto request = invoke(Syscall.ipcReceive, endpoint);
    require(request.result == 0 && request.word == 0x1234 && request.token != 0);
    require(invoke(Syscall.ipcReply, request.token, 0x5678).result == 0);
    require(invoke(Syscall.ipcReply, request.token, 0).result == -cast(long) Result.stale);
    request = invoke(Syscall.ipcReceive, endpoint);
    require(request.result == 0 && request.word == 0xbeef);
    busy(80_000_000);
    write("PASS userspace server checked one-use reply token\n");
}

extern (C) void user_main(ulong taskId) @nogc nothrow
{
    require(invoke(Syscall.abiVersion).result == nativeAbiVersion);
    foreach (iteration; 0 .. 4)
    {
        write("hello from isolated D user task\n");
        busy(8_000_000);
        invoke(Syscall.yield_);
    }

    if (taskId == 1)
    {
        client();
        // Deliberate final fault: the kernel must contain it to this task.
        import arch.target : isolationProbe;

        volatileStore(cast(ubyte*) isolationProbe, cast(ubyte) 0);
        require(false);
    }
    else
        server();

    invoke(Syscall.exit_);
    while (true)
    {
    }
}
