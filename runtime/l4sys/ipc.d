module runtime.l4sys.ipc;

import abi.native : Message, Result, Syscall;
import runtime.native.syscall : invokeMessage;

private struct CompatUtcb
{
    ulong[63] words;
    ulong reserved;
    ulong bufferDescriptor;
    ulong[58] buffers;
    ulong error;
    ulong freeMarker;
    ulong[3] user;
}

static assert(CompatUtcb.sizeof == 1024 && CompatUtcb.bufferDescriptor.offsetof == 512
        && CompatUtcb.error.offsetof == 984);

align(1024) private __gshared CompatUtcb runtimeUtcb;
private __gshared ulong listenEndpoint, implicitReply;

extern (C) CompatUtcb* l4_utcb() @nogc nothrow
{
    return &runtimeUtcb;
}

private struct Tag
{
    long raw;
}

private union Timeout
{
    uint raw;
}

private Tag transfer(Syscall operation, ulong object, CompatUtcb* utcb, Tag tag,
        ulong ticks) @nogc nothrow
{
    enum ipcError = 0x8000;
    enum nonexistent = 0x04;
    enum aborted = 0x0e;
    if (utcb is null)
        return Tag(ipcError);
    utcb.error = aborted;
    auto label = tag.raw >> 16;
    auto length = cast(uint)(tag.raw & 0x3f);
    Message message;
    if ((tag.raw & 0xffc0) || length > message.words.length
            || label < int.min || label > int.max)
        return Tag(ipcError);
    message.label = cast(uint) label;
    message.length = length;
    message.words[0 .. length] = utcb.words[0 .. length];
    if (operation == Syscall.ipcReplyMessage)
        implicitReply = 0;
    auto reply = invokeMessage(operation, object, message, ticks);
    if (reply.result == 0)
    {
        utcb.error = 0;
        if (operation == Syscall.ipcSendMessage || operation == Syscall.ipcReplyMessage)
            return Tag(0);
        if (operation == Syscall.ipcReceiveMessage)
            implicitReply = reply.token;
        utcb.words[0 .. message.length] = message.words[0 .. message.length];
        auto raw = (cast(ulong) cast(long) cast(int) message.label << 16) | message.length;
        return Tag(cast(long) raw);
    }
    if (reply.result == -cast(long) Result.stale || reply.result == -cast(long) Result.denied)
        utcb.error = nonexistent;
    else if (reply.result == -cast(long) Result.cancelled && ticks)
        utcb.error = operation == Syscall.ipcReceiveMessage ? 0x03 : 0x02;
    return Tag(ipcError);
}

private Tag unsupported(CompatUtcb* utcb) @nogc nothrow
{
    if (utcb !is null)
        utcb.error = 0x0e;
    return Tag(0x8000);
}

private bool relativeTicks(ushort encoding, out ulong ticks) @nogc nothrow
{
    if (!encoding)
        return true;
    ulong mantissa = encoding & 1023;
    if (!mantissa || (encoding & 0x8000))
        return false;
    ulong microseconds = mantissa << (encoding >> 10);
    ticks = (microseconds + 9999) / 10000 + 1;
    return true;
}

extern (C) Tag l4_ipc_call(ulong object, CompatUtcb* utcb, Tag tag, Timeout timeout) @nogc nothrow
{
    return timeout.raw ? unsupported(utcb) : transfer(Syscall.ipcCallMessage, object, utcb, tag, 0);
}

extern (C) Tag l4_ipc_send(ulong object, CompatUtcb* utcb, Tag tag, Timeout timeout) @nogc nothrow
{
    ulong ticks;
    return relativeTicks(cast(ushort)(timeout.raw >> 16), ticks)
        ? transfer(Syscall.ipcSendMessage, object, utcb, tag, ticks) : unsupported(utcb);
}

extern (C) void l4core_ipc_listen(ulong endpoint) @nogc nothrow
{
    listenEndpoint = endpoint;
}

extern (C) Tag l4_ipc_wait(CompatUtcb* utcb, ulong* label, Timeout timeout) @nogc nothrow
{
    ulong ticks;
    if (!relativeTicks(cast(ushort) timeout.raw, ticks))
        return unsupported(utcb);
    auto tag = transfer(Syscall.ipcReceiveMessage, listenEndpoint, utcb, Tag(0), ticks);
    if (!(tag.raw & 0x8000) && label !is null)
        *label = 0;
    return tag;
}

extern (C) Tag l4_ipc_reply(ulong replyCap, CompatUtcb* utcb, Tag tag, Timeout timeout) @nogc nothrow
{
    enum invalidCap = ~0UL << 11;
    if (replyCap != invalidCap || timeout.raw)
        return unsupported(utcb);
    auto token = implicitReply;
    if (!token)
    {
        if (utcb !is null)
            utcb.error = 0x04;
        return Tag(0x8000);
    }
    return transfer(Syscall.ipcReplyMessage, token, utcb, tag, 0);
}
