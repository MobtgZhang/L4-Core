module tests.userspace.child;

import abi.native;
import core.volatile : volatileLoad, volatileStore;
import runtime.native.syscall;

private __gshared ulong imageData = 0x4c344348494c44UL;
private __gshared ulong imageBss;

private bool delegatedFault() @nogc nothrow
{
    Reply offered;
    do
        offered = invoke(Syscall.capTake);
    while (offered.result == -cast(long) Result.wouldBlock);
    if (offered.result != 0 || !offered.word
            || invoke(Syscall.capTake, 1).result != -cast(long) Result.invalid
            || invoke(Syscall.capTake).result != -cast(long) Result.wouldBlock
            || invoke(Syscall.ipcSend, offered.word, 1).result != -cast(long) Result.denied)
        return false;
    auto derived = invoke(Syscall.capDerive, offered.word, Rights.read);
    if (derived.result <= 0)
        return false;
    auto address = reserve(1);
    if (address <= 0 || open("/etc/motd") <= 0)
        return false;
    volatileStore(cast(ubyte*) address + 4095, 42);
    return volatileLoad(cast(ubyte*) address) == 0x5a
        && invoke(Syscall.ipcReceive, derived.result).result == -cast(long) Result.stale
        && invoke(Syscall.ipcReceive, offered.word).result == -cast(long) Result.stale;
}

extern (C) void user_main(ulong taskId) @nogc nothrow
{
    if (taskId > 2 && volatileLoad(&imageData) == 0x4c344348494c44UL
            && volatileLoad(&imageBss) == 0
            && spawnProcess(bootstrapFactoryCapability, "/boot/child.elf").result == -cast(long) Result.stale
            && delegatedFault())
    {
        volatileStore(&imageBss, 42);
        invoke(Syscall.exit_, 42);
    }
    write("FAIL child ELF assertion\n");
    invoke(Syscall.exit_, 1);
}
