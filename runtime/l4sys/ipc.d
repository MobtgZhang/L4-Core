module runtime.l4sys.ipc;

import abi.native : Result, Syscall;
import runtime.native.syscall : invoke;

private struct CompatUtcb
{
    ulong word;
    ulong error;
}

private struct Tag
{
    long raw;
}

private union Timeout
{
    uint raw;
}

extern (C) Tag l4_ipc_call(ulong object, CompatUtcb* utcb, Tag tag, Timeout timeout) @nogc nothrow
{
    enum oneWord = 1;
    enum ipcError = 0x8000;
    enum nonexistent = 0x04;
    enum aborted = 0x0e;
    if (utcb is null)
        return Tag(ipcError);
    utcb.error = aborted;
    if (tag.raw != oneWord || timeout.raw)
        return Tag(ipcError);
    auto reply = invoke(Syscall.ipcCall, object, utcb.word);
    if (reply.result == 0)
    {
        utcb.word = reply.word;
        utcb.error = 0;
        return Tag(oneWord);
    }
    if (reply.result == -cast(long) Result.stale || reply.result == -cast(long) Result.denied)
        utcb.error = nonexistent;
    return Tag(ipcError);
}
