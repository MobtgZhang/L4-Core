module tests.userspace.spinner;

import abi.native;
import core.volatile : volatileLoad, volatileStore;
import runtime.native.syscall;

extern (C) void user_main(ulong) @nogc nothrow
{
    if (invoke(Syscall.cpuAffinity, 2).result != 0)
        return;
    auto location = invoke(Syscall.cpuAffinity);
    if (location.result != 0 || location.word != 1)
        return;
    Reply gate;
    do
        gate = invoke(Syscall.capTake);
    while (gate.result == -cast(long) Result.wouldBlock);
    if (gate.result != 0 || invoke(Syscall.ipcSend, gate.word, 0x51, 100).result != 0)
        return;
    auto address = cast(ubyte*) &gate;
    for (;;)
        volatileStore(address, cast(ubyte)(volatileLoad(address) + 1));
}
