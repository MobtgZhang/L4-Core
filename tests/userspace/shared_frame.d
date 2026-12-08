module tests.userspace.shared_frame;

import abi.native;
import core.volatile : volatileLoad, volatileStore;
import runtime.native.syscall;

private Reply take() @nogc nothrow
{
    Reply offered;
    do
        offered = invoke(Syscall.capTake);
    while (offered.result == -cast(long) Result.wouldBlock);
    return offered;
}

private void exercise(ulong taskId) @nogc nothrow
{
    auto topology = invoke(Syscall.cpuAffinity);
    ulong cpu = taskId == 4 && (topology.token & 4) ? 2 : (topology.token & 2 ? 1 : 0);
    if (topology.result != 0 || invoke(Syscall.cpuAffinity, 1UL << cpu).result != 0
            || invoke(Syscall.cpuAffinity).word != cpu)
        return;
    auto gate = take();
    if (gate.result != 0 || invoke(Syscall.ipcSend, gate.word, 0x52, 200).result != 0)
        return;
    auto frame = take();
    if (frame.result != 0)
        return;
    auto grant = invoke(Syscall.capDerive, frame.word, Rights.grant);
    auto branch = invoke(Syscall.capDerive, frame.word, Rights.read | Rights.control);
    if (grant.result <= 0 || branch.result <= 0
            || invoke(Syscall.frameMap, grant.result).result != -cast(long) Result.denied)
        return;
    auto original = invoke(Syscall.frameMap, frame.word);
    auto delegated = invoke(Syscall.frameMap, branch.result);
    if (original.result != 0 || delegated.result != 0 || original.word == delegated.word)
        return;
    auto bytes = cast(ubyte*) original.word;
    auto mode = volatileLoad(bytes);
    if ((mode != 1 && mode != 2) || volatileLoad(cast(ubyte*) delegated.word) != mode
            || invoke(Syscall.frameUnmap, delegated.word).result != 0
            || invoke(Syscall.frameUnmap, delegated.word).result != -cast(long) Result.notFound)
        return;
    delegated = invoke(Syscall.frameMap, branch.result);
    if (delegated.result != 0 || invoke(Syscall.capRevoke, branch.result).result != 0
            || invoke(Syscall.frameUnmap, delegated.word).result != -cast(long) Result.notFound
            || invoke(Syscall.frameMap, branch.result).result != -cast(long) Result.stale
            || volatileLoad(bytes) != mode
            || invoke(Syscall.ipcSend, gate.word, 0x53, 200).result != 0)
        return;
    if (mode == 1)
        volatileStore(bytes, cast(ubyte) 3);
    else
        while (volatileLoad(bytes) == mode)
        {
        }
}

extern (C) void user_main(ulong taskId) @nogc nothrow
{
    exercise(taskId);
    write("FAIL shared frame probe\n");
    invoke(Syscall.exit_, 1);
}
