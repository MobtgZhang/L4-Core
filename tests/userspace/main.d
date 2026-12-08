module tests.userspace.main;

import abi.native;
import abi.root_reader;
import runtime.native.syscall;
import core.volatile : volatileLoad, volatileStore;

// Both initial tasks receive a capability for the same endpoint in slot 1.
extern (C) void native_fault_probe() @nogc nothrow;
extern (C) int l4sys_probe(ulong endpoint, ulong readOnly) @nogc nothrow;
extern (C) int l4sys_multiword_probe(ulong endpoint) @nogc nothrow;
extern (C) int l4sys_server_probe(ulong endpoint) @nogc nothrow;
extern (C) int l4sys_send_probe(ulong endpoint, uint timed) @nogc nothrow;
extern (C) int l4sys_receive_timeout_probe() @nogc nothrow;

enum ulong endpoint = 0x1_0000_0001UL;
private __gshared ulong imageData = 0x4c34454c46UL;
private __gshared ulong imageBss;

pragma(inline, false) private void require(bool condition) @nogc nothrow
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

version (X86_64)
private void storageInterrupt() @nogc nothrow
{
    enum selector = bootstrapStorageIrqCapability;
    auto result = rearmIrq(selector);
    if (result == -cast(long) Result.stale)
        return;
    require(result == 0 && rearmIrq(selector) == -cast(long) Result.busy);
    require(waitIrq(selector, 2) == -cast(long) Result.cancelled);
    long file = open("/usr/share/fonts/SarasaMonoSC-Regular.ttf");
    ubyte[128] buffer;
    require(file > 0);
    foreach (iteration; 0 .. 2)
    {
        require(seek(file, 8191) == 0 && read(file, buffer) == buffer.length);
        require(waitIrq(selector, 100) == 0);
        require(waitIrq(selector) == -cast(long) Result.wouldBlock);
        if (iteration == 0)
            require(rearmIrq(selector) == 0);
    }
    require(close(file) == 0);
    require(rearmIrq(selector) == 0 && invoke(Syscall.capRevoke, selector).result == 0);
    require(waitIrq(selector) == -cast(long) Result.stale);
    write("PASS capability-scoped VirtIO MSI-X delivery, timeout, rearm and revoke\n");
}

/** Exercise the actual syscall and fault boundary, rather than kernel mocks.
 * Each task uses the same heap address with independent physical ownership.
 */
private void management(ulong taskId) @nogc nothrow
{
    require(volatileLoad(&imageData) == 0x4c34454c46UL && volatileLoad(&imageBss) == 0);
    volatileStore(&imageData, taskId);
    volatileStore(&imageBss, taskId + 1);
    invoke(Syscall.yield_);
    require(volatileLoad(&imageData) == taskId && volatileLoad(&imageBss) == taskId + 1);
    write("PASS userspace ELF data and zero-filled BSS are isolated\n");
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
    require(fileSize(file) == expected.length);
    require(read(file, buffer) == expected.length && buffer[0 .. expected.length] == expected);
    require(seekEnd(file, -1) == 0 && read(file, buffer) == 1 && buffer[0] == '\n');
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
    require(fileSize(file) == message.length);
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
    write("PASS userspace file size and end-relative seek\n");
}

private void client() @nogc nothrow
{
    require(invoke(Syscall.ipcSend, 0, 0).result == -cast(long) Result.stale);
    auto child = invoke(Syscall.capDerive, endpoint, Rights.read);
    require(child.result > 0);
    require(invoke(Syscall.ipcSend, child.result, 0).result == -cast(long) Result.denied);

    require(l4sys_probe(endpoint, child.result) == 0);
    write("PASS L4Sys C one-word call reached a Native IPC server\n");
    write("L4-DIFF ipc-word request=1234 reply=5678\n");
    require(l4sys_multiword_probe(endpoint) == 0);
    write("L4-DIFF ipc-multi request=-9:8 reply=19:2 empty=7:-7\n");
    write("L4-DIFF utcb mr=0:63 br=512:58 tcr=984 user-preserved\n");
    Message malformed;
    malformed.length = 9;
    require(invokeMessage(Syscall.ipcSendMessage, endpoint, malformed).result == -cast(long) Result.invalid);
    Message notification;
    notification.label = 0x5a;
    notification.words[] = ulong.max;
    require(invokeMessage(Syscall.ipcSendMessage, endpoint, notification).result == 0);
    require(l4sys_send_probe(endpoint, 0) == 0);
    require(invoke(Syscall.ipcSend, endpoint, 0xbeef).result == 0);
    // The server stays runnable but does not receive this message. Timer expiry
    // must remove the queued sender and return cancellation to this client.
    require(l4sys_send_probe(endpoint, 1) == 0);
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
    require(invoke(Syscall.ipcReceiveMessage, endpoint, 1).result == -cast(long) Result.invalid);
    require(invoke(Syscall.ipcReceiveMessage, endpoint, 8).result == -cast(long) Result.denied);
    require(l4sys_server_probe(endpoint) == 0);
    Message message;
    request = invokeMessage(Syscall.ipcReceiveMessage, endpoint, message);
    require(request.result == 0 && request.token == 0 && message.length == 0 && message.label == 0x5a);
    foreach (word; message.words)
        require(word == 0);
    request = invokeMessage(Syscall.ipcReceiveMessage, endpoint, message);
    require(request.result == 0 && request.token == 0 && message.length == 0 && message.label == 0x5a);
    write("L4-DIFF ipc-send label=90 words=0\n");
    request = invoke(Syscall.ipcReceive, endpoint);
    require(request.result == 0 && request.word == 0xbeef);
    busy(80_000_000);
    write("PASS userspace server checked one-use reply token\n");
    // The client has exited after its deliberate privilege fault. No other
    // runnable task remains: timeout progress must survive the idle interval.
    message.length = uint.max;
    message.label = uint.max;
    message.words[] = ulong.max;
    auto timeout = invokeMessage(Syscall.ipcReceiveMessage, endpoint, message, 2);
    require(timeout.result == -cast(long) Result.cancelled && !timeout.word && !timeout.token
            && message.length == uint.max && message.label == uint.max);
    foreach (word; message.words)
        require(word == ulong.max);
    require(l4sys_receive_timeout_probe() == 0);
    write("PASS L4Sys C send wait reply and relative timeout\n");
    write("PASS userspace IPC timeout with no runnable peer\n");
    write("L4-DIFF receive-timeout\n");
}

private ulong offerEndpoint(ulong handle) @nogc nothrow
{
    enum rights = Rights.read | Rights.grant;
    auto source = invoke(Syscall.capDerive, endpoint, rights | Rights.control);
    require(source.result > 0);
    require(invoke(Syscall.capOffer, handle, source.result, 0).result == -cast(long) Result.invalid);
    require(invoke(Syscall.capOffer, handle, source.result, Rights.write).result == -cast(long) Result.denied);
    require(invoke(Syscall.capOffer, handle, source.result, rights).result == 0);
    return source.result;
}

private void waitForChild(ulong handle, ulong source) @nogc nothrow
{
    auto fault = waitPageFault(handle, 100);
    require(fault.word != 0 && !(fault.word & 4095) && fault.token && fault.result == MemoryAccess.write);
    require(invoke(Syscall.pagerResolve, handle, fault.word + 4096, fault.result).result == -cast(long) Result.invalid);
    require(invoke(Syscall.pagerResolve, handle, fault.word, MemoryAccess.execute).result == -cast(long) Result.invalid);
    require(invoke(Syscall.capRevoke, source).result == 0);
    auto backing = reserve(1);
    require(backing > 0);
    volatileStore(cast(ubyte*) backing, 0x5a);
    require(supplyPage(handle, 0, backing) == -cast(long) Result.stale);
    require(supplyPage(handle, fault.token, backing + 1) == -cast(long) Result.invalid);
    require(supplyPage(handle, fault.token, 4096) == -cast(long) Result.denied);
    require(supplyPage(handle, fault.token, backing) == 0);
    require(supplyPage(handle, fault.token, backing) == -cast(long) Result.stale);
    require(volatileLoad(cast(ubyte*) backing + 4095) == 0 && release(backing) == 0);
    expectExit(handle, 42);
    require(invoke(Syscall.processWait, handle).result == -cast(long) Result.stale);
    require(invoke(Syscall.pagerPoll, handle).result == -cast(long) Result.stale);
}

private void processLifecycle() @nogc nothrow
{
    enum factory = bootstrapFactoryCapability;
    enum executable = "/boot/child.elf";
    require(spawnProcess(consoleCapability, executable).result == -cast(long) Result.denied);
    require(invoke(Syscall.processSpawn, factory, 1, executable.length).result == -cast(long) Result.denied);
    require(spawnProcess(factory, "/tmp/child.elf").result == -cast(long) Result.denied);
    require(spawnProcess(factory, "/boot/../boot/child.elf").result == -cast(long) Result.invalid);
    require(spawnProcess(factory, "/boot/missing.elf").result == -cast(long) Result.notFound);
    require(spawnProcess(factory, "/etc/motd").result == -cast(long) Result.invalid);
    auto first = spawnProcess(factory, executable);
    auto second = spawnProcess(factory, executable);
    require(first.result == 0 && second.result == 0 && first.word != second.word);
    require(spawnProcess(factory, executable).result == -cast(long) Result.exhausted);
    auto timeout = waitPageFault(first.word, 1);
    require(timeout.result == -cast(long) Result.cancelled && !timeout.word && !timeout.token);
    auto firstSource = offerEndpoint(first.word);
    auto secondSource = offerEndpoint(second.word);
    waitForChild(first.word, firstSource);
    require(invoke(Syscall.capOffer, first.word, secondSource, Rights.read).result == -cast(long) Result.stale);
    auto replacement = spawnProcess(factory, executable);
    require(replacement.result == 0 && replacement.word != first.word
            && cast(uint) replacement.word == cast(uint) first.word);
    waitForChild(replacement.word, offerEndpoint(replacement.word));
    waitForChild(second.word, secondSource);
    write("PASS userspace pager supplied a private page and rejected replay\n");
    write("PASS userspace pager wait timed out and could be retried\n");
    write("PASS capability-scoped process spawn, wait and slot reuse\n");
    write("PASS attenuated parent-to-child capability delegation and revocation\n");
    auto cancelled = spawnProcess(factory, executable);
    require(cancelled.result == 0);
    auto cancelledSource = offerEndpoint(cancelled.word);
    require(waitPageFault(cancelled.word, 100).result == MemoryAccess.write);
    require(invoke(Syscall.processWait, cancelled.word, 1).result == -cast(long) Result.cancelled);
    require(invoke(Syscall.processCancel, cancelled.word, 1).result == -cast(long) Result.invalid);
    require(cancelProcess(cancelled.word) == 0);
    require(cancelProcess(cancelled.word) == -cast(long) Result.stale);
    auto outcome = invoke(Syscall.processWait, cancelled.word);
    require(outcome.result == 0 && cast(long) outcome.word == -cast(long) Result.cancelled);
    require(cancelProcess(cancelled.word) == -cast(long) Result.stale);
    require(invoke(Syscall.capRevoke, cancelledSource).result == 0);
    write("PASS parent cancelled a page-faulted child and reaped its exit status\n");
    auto rejected = spawnProcess(factory, executable);
    require(rejected.result == 0);
    auto rejectedSource = offerEndpoint(rejected.word);
    auto fault = waitPageFault(rejected.word, 100);
    require(fault.result == MemoryAccess.write && fault.token);
    require(rejectPageFault(rejected.word, 0) == -cast(long) Result.stale);
    require(invoke(Syscall.pagerReject, 0, fault.token, 1).result == -cast(long) Result.invalid);
    require(rejectPageFault(0, fault.token) == 0);
    require(rejectPageFault(0, fault.token) == -cast(long) Result.stale);
    expectExit(rejected.word, -cast(long) Result.denied);
    require(invoke(Syscall.capRevoke, rejectedSource).result == 0);
    write("PASS userspace pager rejected a fault and retired its reply token\n");
    migrationWriteFault();
    remoteCancellation();
    independentPager();
    frameSharing();
    auto orphan = spawnProcess(factory, executable);
    require(orphan.result == 0 && offerEndpoint(orphan.word) != 0
            && waitPageFault(orphan.word, 100).result == MemoryAccess.write);
    write("PASS root task mediated anonymous faults from an independent child ELF\n");
}

private void pin(ulong cpu) @nogc nothrow
{
    require(invoke(Syscall.cpuAffinity, 1UL << cpu).result == 0);
    auto placement = invoke(Syscall.cpuAffinity);
    require(placement.result == 0 && placement.word == cpu);
}

private void migrationMappings() @nogc nothrow
{
    auto topology = invoke(Syscall.cpuAffinity);
    require(topology.result == 0 && topology.token);
    if (!(topology.token & 2))
        return;

    auto address = reserve(1);
    require(address > 0);
    auto byteAddress = cast(ubyte*) address;
    pin(0);
    volatileStore(byteAddress, cast(ubyte) 0x71);
    pin(1);
    require(volatileLoad(byteAddress) == 0x71);
    require(protect(address, MemoryAccess.read) == 0);
    pin(0);
    require(volatileLoad(byteAddress) == 0x71);
    pin(1);
    require(release(address) == 0 && reserve(1, MemoryAccess.read) == address);
    pin(0);
    require(volatileLoad(byteAddress) == 0);
    pin(1);
    require(volatileLoad(byteAddress) == 0 && release(address) == 0);
    require(invoke(Syscall.cpuAffinity, topology.token).result == 0);
    write("PASS cross-CPU mapping downgrade release and remap\n");
}

private void expectExit(ulong handle, long code) @nogc nothrow
{
    auto outcome = invoke(Syscall.processWait, handle, 200);
    require(outcome.result == 0 && cast(long) outcome.word == code);
}

private Message readRoot(ulong endpoint, const(char)[] path, ulong offset) @nogc nothrow
{
    require(path.length <= rootReaderPathLimit);
    Message message;
    message.label = RootReader.read;
    message.length = cast(uint)(2 + (path.length + 7) / 8);
    message.words[0] = offset;
    message.words[1] = path.length;
    (cast(char*) &message.words[2])[0 .. path.length] = path;
    require(invokeMessage(Syscall.ipcCallMessage, endpoint, message, 200).result == 0);
    return message;
}

pragma(inline, false)
private void userspaceRoot() @nogc nothrow
{
    enum volume = bootstrapRootVolumeCapability;
    auto sectors = invoke(Syscall.blockSectors, volume).result;
    if (sectors == -cast(long) Result.stale)
        return;
    require(sectors > 0);
    ubyte[512] buffer;
    require(invoke(Syscall.blockRead, volume, sectors, cast(ulong) buffer.ptr).result == -cast(long) Result.invalid);
    require(invoke(Syscall.blockRead, volume, 0, 1).result == -cast(long) Result.denied);
    auto service = invoke(Syscall.endpointCreate, bootstrapFactoryCapability);
    auto reader = spawnProcess(bootstrapFactoryCapability, "/boot/root-reader.elf");
    require(service.result == 0 && reader.result == 0);
    require(invoke(Syscall.capOffer, reader.word, volume, Rights.write).result == -cast(long) Result.denied);
    require(invoke(Syscall.capOffer, reader.word, volume, Rights.read).result == 0);
    long offered;
    do
    {
        offered = invoke(Syscall.capOffer, reader.word, service.word, Rights.read).result;
        if (offered == -cast(long) Result.busy)
            invoke(Syscall.yield_);
    }
    while (offered == -cast(long) Result.busy);
    require(offered == 0);
    enum expected = "D-L4 persistent EXT4 root filesystem\n";
    auto response = readRoot(service.word, "/etc/motd", 5);
    require(response.label == Result.ok && response.words[0] == expected.length - 5);
    require((cast(const(char)*) &response.words[1])[0 .. expected.length - 5] == expected[5 .. $]);
    response = readRoot(service.word, "/etc/../motd", 0);
    require(response.label == Result.invalid && !response.length);
    require(invoke(Syscall.capRevoke, volume).result == 0);
    response = readRoot(service.word, "/etc/motd", 0);
    require(response.label == Result.stale && !response.length);
    Message stop;
    stop.label = RootReader.stop;
    require(invokeMessage(Syscall.ipcCallMessage, service.word, stop, 200).result == 0 && stop.label == Result.ok);
    expectExit(reader.word, 0);
    require(invoke(Syscall.capRevoke, service.word).result == 0);
    write("PASS userspace EXT4 root reader IPC and partition capability revocation\n");
}

pragma(inline, false)
private void remoteCancellation() @nogc nothrow
{
    auto topology = invoke(Syscall.cpuAffinity);
    if (!(topology.token & 2))
        return;
    pin(0);
    foreach (attempt; 0 .. 3)
    {
        auto child = spawnProcess(bootstrapFactoryCapability, "/boot/spinner.elf");
        require(child.result == 0);
        require(invoke(Syscall.capOffer, child.word, endpoint, Rights.write).result == 0);
        auto message = invoke(Syscall.ipcReceive, endpoint, 0, 100);
        require(message.result == 0 && message.word == 0x51);
        busy(500_000);
        require(cancelProcess(child.word) == 0);
        expectExit(child.word, -cast(long) Result.cancelled);
    }
    require(invoke(Syscall.cpuAffinity, topology.token).result == 0);
}

private void migrationWriteFault() @nogc nothrow
{
    auto topology = invoke(Syscall.cpuAffinity);
    require(topology.result == 0 && topology.token);
    if (!(topology.token & 2))
        return;
    foreach (cpu; 0 .. 2)
    {
        auto child = spawnProcess(bootstrapFactoryCapability, "/boot/protection.elf");
        require(child.result == 0);
        auto fault = waitPageFault(child.word, 100);
        require(fault.result == MemoryAccess.write && fault.word && fault.token);
        require(invoke(Syscall.pagerSupply, child.word, fault.token).result == 0);
        uint rights = Rights.read | (cpu ? Rights.grant : 0);
        auto direction = invoke(Syscall.capOffer, child.word, endpoint, rights);
        require(direction.result == 0);
        expectExit(child.word, -cast(long) Result.denied);
    }
    write("PASS hardware write protection after migration to both CPUs\n");
}

private void independentPager() @nogc nothrow
{
    enum executable = "/boot/pager.elf";
    auto handler = spawnProcess(bootstrapFactoryCapability, executable);
    auto client = spawnProcess(bootstrapFactoryCapability, executable);
    require(handler.result == 0 && cast(uint) handler.word == 3);
    require(client.result == 0 && cast(uint) client.word == 4);
    require(invoke(Syscall.pagerBind, client.word, client.word).result == -cast(long) Result.invalid);
    require(invoke(Syscall.pagerBind, client.word, handler.word).result == 0);
    require(invoke(Syscall.pagerBind, handler.word, client.word).result == -cast(long) Result.invalid);
    require(invoke(Syscall.pagerPoll, client.word).result == -cast(long) Result.denied);
    auto gate = offerEndpoint(client.word);
    expectExit(handler.word, 43);
    expectExit(client.word, -cast(long) Result.cancelled);
    require(invoke(Syscall.capRevoke, gate).result == 0);
    write("PASS pager binding and client cancellation on pager exit\n");
}

pragma(inline, false)
private void frameSharing() @nogc nothrow
{
    auto topology = invoke(Syscall.cpuAffinity);
    pin(0);
    auto channel = invoke(Syscall.endpointCreate, bootstrapFactoryCapability);
    require(channel.result == 0 && channel.word);
    require(invoke(Syscall.endpointCreate, endpoint).result == -cast(long) Result.denied);
    auto source = reserve(1);
    require(source > 0);
    foreach (ubyte mode; 0 .. 2)
    {
        volatileStore(cast(ubyte*) source, cast(ubyte)(mode + 1));
        auto frame = invoke(Syscall.frameSnapshot, source);
        require(frame.result == 0);
        ulong[2] children;
        auto probes = children[0 .. mode + 1];
        foreach (ref handle; probes)
        {
            auto child = spawnProcess(bootstrapFactoryCapability, "/boot/shared-frame.elf");
            require(child.result == 0);
            handle = child.word;
            require(invoke(Syscall.capOffer, handle, channel.word, Rights.write).result == 0);
            auto ready = invoke(Syscall.ipcReceive, channel.word, 0, 200);
            require(ready.result == 0 && ready.word == 0x52);
            require(invoke(Syscall.capOffer, handle, frame.word,
                        Rights.read | Rights.grant | Rights.control).result == 0);
            ready = invoke(Syscall.ipcReceive, channel.word, 0, 200);
            require(ready.result == 0 && ready.word == 0x53);
        }
        if (mode)
        {
            busy(500_000);
            require(invoke(Syscall.capRevoke, frame.word).result == 0);
        }
        foreach (handle; probes)
            expectExit(handle, -cast(long) Result.denied);
        if (!mode)
            require(invoke(Syscall.capRevoke, frame.word).result == 0);
    }
    require(invoke(Syscall.capRevoke, channel.word).result == 0);
    require(invoke(Syscall.ipcReceive, channel.word, 0, 1).result == -cast(long) Result.stale);
    require(release(source) == 0 && invoke(Syscall.cpuAffinity, topology.token).result == 0);
    write("PASS private IPC endpoint and read-only shared frame revocation\n");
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
    require(invoke(Syscall.abiVersion).result == nativeAbiVersion && taskId <= 2);
    foreach (iteration; 0 .. 4)
    {
        write("hello from isolated D user task\n");
        busy(8_000_000);
        invoke(Syscall.yield_);
    }

    management(taskId);
    if (taskId == 1)
    {
        require(invoke(Syscall.blockSectors, bootstrapRootVolumeCapability).result == -cast(long) Result.stale);
        version (X86_64)
            require(rearmIrq(bootstrapStorageIrqCapability) == -cast(long) Result.stale);
        client();
        // Deliberate final fault: the kernel must contain it to this task.
        import arch.target : isolationProbe;

        volatileStore(cast(ubyte*) isolationProbe, cast(ubyte) 0);
        require(false);
    }
    else
    {
        server();
        version (X86_64)
            storageInterrupt();
        migrationMappings();
        processLifecycle();
        userspaceRoot();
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
