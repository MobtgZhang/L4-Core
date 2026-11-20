module tests.userspace.main;

import abi.native;
import runtime.native.syscall;
import core.volatile : volatileLoad, volatileStore;

// Both initial tasks receive a capability for the same endpoint in slot 1.
extern (C) void native_fault_probe() @nogc nothrow;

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

/** Exercise the actual syscall and fault boundary, rather than kernel mocks.
 * Each task uses the same heap address with independent physical ownership.
 */
private void management(ulong taskId) @nogc nothrow
{
    require(invoke(cast(Syscall) ulong.max).result == -cast(long) Result.unsupported);
    require(reserve(65) == -cast(long) Result.invalid);
    require(reserve(1, 7) == -cast(long) Result.denied);
    long allocation = reserve(3);
    require(allocation > 0);
    ulong address = cast(ulong) allocation;
    foreach (page; 0 .. 3)
    {
        auto pointer = cast(ubyte*)(address + page * 4096);
        require(volatileLoad(pointer) == 0);
        volatileStore(pointer, cast(ubyte) taskId);
    }
    invoke(Syscall.yield_);
    foreach (page; 0 .. 3)
        require(volatileLoad(cast(ubyte*)(address + page * 4096)) == taskId);
    char[20] stackMessage = "Checked Stack Buffer";
    require(write(stackMessage[]) == stackMessage.length);
    require(write("\n") == 1);

    long file = open("/etc/motd");
    require(file > 0);
    require(protect(address, MemoryAccess.read) == 0);
    auto buffer = (cast(ubyte*) address)[0 .. 128];
    require(read(file, buffer) == -cast(long) Result.denied);
    require(protect(address, MemoryAccess.read | MemoryAccess.write) == 0);
    auto expected = cast(const(ubyte)[]) "D-L4 persistent EXT4 root filesystem\n";
    require(read(file, buffer) == expected.length && buffer[0 .. expected.length] == expected);
    require(close(file) == 0 && close(file) == -cast(long) Result.stale);
    require(open("/etc/motd", FileMode.write) == -cast(long) Result.unsupported);
    file = open("/usr/share/fonts/SarasaMonoSC-Regular.ttf");
    require(file > 0 && seek(file, 8191) == 0 && read(file, buffer) == buffer.length && close(file) == 0);
    require(invoke(Syscall.deviceRead, consoleCapability, address, 1).result == -cast(long) Result.denied);
    require(invoke(Syscall.deviceWrite, consoleCapability, address, 513).result == -cast(long) Result.invalid);

    auto path = taskId == 1 ? "/tmp/client" : "/tmp/server";
    require(create(path) == 0);
    file = open(path, FileMode.read | FileMode.write);
    require(file > 0);
    auto message = cast(const(ubyte)[]) "CaseSensitive D-L4 File";
    require(writeFile(file, message) == message.length);
    require(remove(path) == -cast(long) Result.busy && seek(file, 0) == 0);
    // This output crosses two pages, exercising checked copies on both sides.
    auto crossing = (cast(ubyte*)(address + 4090))[0 .. message.length];
    require(read(file, crossing) == message.length && crossing == message);
    require(close(file) == 0 && remove(path) == 0);
    require(release(address) == 0 && release(address) == -cast(long) Result.notFound);
    allocation = reserve(1);
    require(allocation == address && volatileLoad(cast(ubyte*) address) == 0);
    // Leave one live region and one description for exit/fault cleanup.
    require(open("/etc/motd") > 0);
    write("PASS userspace demand paging files and managed IO\n");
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
    // The client has exited after its deliberate privilege fault. No other
    // runnable task remains: timeout progress must survive the idle interval.
    require(invoke(Syscall.ipcReceive, endpoint, 0, 2).result == -cast(long) Result.cancelled);
    write("PASS userspace IPC timeout with no runnable peer\n");
}

private const(char)[] field(scope const(char)[] value) @nogc nothrow
{
    foreach (i, character; value)
        if (!character)
            return value[0 .. i];
    require(false);
    return value;
}

/// Run the bootstrap uname diagnostic in user mode through the checked ABI.
/// There is no interactive shell yet; the command runs after the IPC tests.
private void showUname() @nogc nothrow
{
    UtsName identity;
    require(invoke(Syscall.uname, cast(ulong) &identity, UtsName.sizeof - 1).result
            == -cast(long) Result.invalid);
    require(invoke(Syscall.uname, 1, UtsName.sizeof).result == -cast(long) Result.denied);
    require(uname(identity) == 0 && field(identity.sysname[]) == "L4-Core");
    write("\f$ uname -a\n");
    write(field(identity.sysname[]));
    write(" ");
    write(field(identity.nodename[]));
    write(" ");
    write(field(identity.release[]));
    write(" ");
    write(field(identity.version_[]));
    write(" ");
    write(field(identity.machine[]));
    write("\n");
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

    management(taskId);
    if (taskId == 1)
    {
        client();
        // Deliberate final fault: the kernel must contain it to this task.
        import arch.target : isolationProbe;

        volatileStore(cast(ubyte*) isolationProbe, cast(ubyte) 0);
        require(false);
    }
    else
    {
        server();
        showUname();
        // An illegal instruction must reclaim this task without stopping the kernel.
        native_fault_probe();
        require(false);
    }

    invoke(Syscall.exit_);
    while (true)
    {
    }
}
