module tests.userspace.protection;

import abi.native;
import core.volatile : volatileLoad, volatileStore;
import runtime.native.syscall;

private bool pin(ulong cpu) @nogc nothrow
{
    if (invoke(Syscall.cpuAffinity, 1UL << cpu).result != 0)
        return false;
    auto placement = invoke(Syscall.cpuAffinity);
    return placement.result == 0 && placement.word == cpu;
}

private void exercise() @nogc nothrow
{
    auto address = reserve(1);
    if (address <= 0 || !pin(0))
        return;
    auto location = cast(ubyte*) address;
    volatileStore(location, cast(ubyte) 0x37);
    if (!pin(1) || volatileLoad(location) != 0x37)
        return;
    volatileStore(location, cast(ubyte) 0x57);
    Reply direction;
    do
        direction = invoke(Syscall.capTake);
    while (direction.result == -cast(long) Result.wouldBlock);
    if (direction.result != 0 || !direction.word)
        return;
    auto derivation = invoke(Syscall.capDerive, direction.word, Rights.read);
    if (derivation.result <= 0 && derivation.result != -cast(long) Result.denied)
        return;
    ulong destination = derivation.result > 0;
    if (!pin(1 - destination) || protect(address, MemoryAccess.read) != 0
            || !pin(destination) || volatileLoad(location) != 0x57)
        return;
    write(destination ? "PASS primed readonly mapping on CPU 1\n" : "PASS primed readonly mapping on CPU 0\n");
    volatileStore(location, cast(ubyte) 0x63);
}

extern (C) void user_main(ulong taskId) @nogc nothrow
{
    exercise();
    write("FAIL hardware permitted a write after mapping downgrade or probe setup failed\n");
    invoke(Syscall.exit_, 1);
}
