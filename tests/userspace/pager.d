module tests.userspace.pager;

import abi.native;
import core.volatile : volatileLoad, volatileStore;
import runtime.native.syscall;

align(4096) private __gshared ubyte[4096] payload;

private bool serve() @nogc nothrow
{
    auto fault = waitPageFault(0, 100);
    if (fault.result != MemoryAccess.write || !fault.word || !fault.token)
        return false;
    volatileStore(&payload[0], cast(ubyte) 0x67);
    auto source = cast(ulong) &payload[0];
    auto snapshot = invoke(Syscall.frameSnapshot, source);
    if (snapshot.result != 0 || !snapshot.word
            || invoke(Syscall.frameSnapshot, source + 1).result != -cast(long) Result.invalid)
        return false;
    volatileStore(&payload[0], cast(ubyte) 0x42);
    auto attenuated = invoke(Syscall.capDerive, snapshot.word, Rights.grant);
    if (attenuated.result <= 0
            || invoke(Syscall.pagerSupplyFrame, 0, fault.token, attenuated.result).result != -cast(long) Result.denied
            || invoke(Syscall.pagerSupplyFrame, 0, fault.token, snapshot.word).result != 0
            || invoke(Syscall.pagerSupplyFrame, 0, fault.token, snapshot.word).result != -cast(long) Result.stale)
        return false;
    auto abandoned = waitPageFault(0, 100);
    return abandoned.result == MemoryAccess.read && abandoned.word == fault.word + 4096
        && abandoned.token && abandoned.token != fault.token
        && invoke(Syscall.capRevoke, snapshot.word).result == 0
        && invoke(Syscall.pagerSupplyFrame, 0, abandoned.token, attenuated.result).result == -cast(long) Result.stale
        && invoke(Syscall.frameSnapshot, source).result == 0;
}

private void client() @nogc nothrow
{
    Reply offered;
    do
        offered = invoke(Syscall.capTake);
    while (offered.result == -cast(long) Result.wouldBlock);
    if (offered.result != 0)
        return;
    auto address = reserve(2);
    if (address <= 0)
        return;
    auto bytes = cast(ubyte*) address;
    volatileStore(bytes + 4095, cast(ubyte) 0x42);
    if (volatileLoad(bytes) != 0x67)
        return;
    write("PASS independent userspace pager resolved from an immutable frame capability\n");
    volatileLoad(bytes + 4096);
}

extern (C) void user_main(ulong taskId) @nogc nothrow
{
    if (taskId == 3 && serve())
        invoke(Syscall.exit_, 43);
    if (taskId == 4)
        client();
    write("FAIL independent userspace pager assertion\n");
    invoke(Syscall.exit_, 1);
}
