module runtime.native.syscall;

import abi.native;

extern (C) long native_invoke(ulong number, ulong first, ulong second, ulong third,
        ulong* receivedWord, ulong* replyToken) @nogc nothrow;

/// Architecture assembly translates this C interface into the native syscall ABI.
struct Reply
{
    long result;
    ulong word;
    ulong token;
}

pragma(inline, false) Reply invoke(Syscall operation, ulong first = 0, ulong second = 0,
        ulong third = 0) @nogc nothrow
{
    Reply reply;
    reply.result = native_invoke(operation, first, second, third, &reply.word, &reply.token);
    return reply;
}

pragma(inline, false) Reply invokeMessage(Syscall operation, ulong selector, ref Message message,
        ulong timeout = 0) @nogc nothrow
{
    return invoke(operation, selector, cast(ulong) &message, timeout);
}

long write(scope const(char)[] message) @nogc nothrow
{
    return invoke(Syscall.write, cast(ulong) message.ptr, message.length).result;
}

long uname(ref UtsName identity) @nogc nothrow
{
    return invoke(Syscall.uname, cast(ulong) &identity, UtsName.sizeof).result;
}

long waitIrq(ulong selector, ulong timeout = 0) @nogc nothrow
{
    return invoke(Syscall.irqWait, selector, timeout).result;
}

long rearmIrq(ulong selector) @nogc nothrow
{
    return invoke(Syscall.irqRearm, selector).result;
}

long reserve(ulong pages, uint flags = MemoryAccess.read | MemoryAccess.write) @nogc nothrow
{
    return invoke(Syscall.memoryReserve, pages, flags).result;
}

long release(ulong address) @nogc nothrow
{
    return invoke(Syscall.memoryRelease, address).result;
}

long protect(ulong address, uint flags) @nogc nothrow
{
    return invoke(Syscall.memoryProtect, address, flags).result;
}

long open(scope const(char)[] path, uint mode = FileMode.read) @nogc nothrow
{
    return invoke(Syscall.fileOpen, cast(ulong) path.ptr, path.length, mode).result;
}

Reply spawnProcess(ulong factory, scope const(char)[] path) @nogc nothrow
{
    return invoke(Syscall.processSpawn, factory, cast(ulong) path.ptr, path.length);
}

long cancelProcess(ulong child) @nogc nothrow
{
    return invoke(Syscall.processCancel, child).result;
}

Reply waitPageFault(ulong child, ulong timeout = 0) @nogc nothrow
{
    return invoke(Syscall.pagerWait, child, timeout);
}

long supplyPage(ulong child, ulong token, ulong sourcePage = 0) @nogc nothrow
{
    return invoke(Syscall.pagerSupply, child, token, sourcePage).result;
}

long rejectPageFault(ulong child, ulong token) @nogc nothrow
{
    return invoke(Syscall.pagerReject, child, token).result;
}

long read(ulong handle, ubyte[] buffer) @nogc nothrow
{
    return invoke(Syscall.fileRead, handle, cast(ulong) buffer.ptr, buffer.length).result;
}

long writeFile(ulong handle, scope const(ubyte)[] buffer) @nogc nothrow
{
    return invoke(Syscall.fileWrite, handle, cast(ulong) buffer.ptr, buffer.length).result;
}

long close(ulong handle) @nogc nothrow
{
    return invoke(Syscall.fileClose, handle).result;
}

long seek(ulong handle, ulong offset) @nogc nothrow
{
    return invoke(Syscall.fileSeek, handle, offset).result;
}

long fileSize(ulong handle) @nogc nothrow
{
    return invoke(Syscall.fileSize, handle).result;
}

long seekEnd(ulong handle, long displacement = 0) @nogc nothrow
{
    return invoke(Syscall.fileSeekEnd, handle, cast(ulong) displacement).result;
}

long create(scope const(char)[] path, bool directory = false) @nogc nothrow
{
    return invoke(Syscall.fileCreate, cast(ulong) path.ptr, path.length, directory ? 1 : 2).result;
}

long remove(scope const(char)[] path) @nogc nothrow
{
    return invoke(Syscall.fileRemove, cast(ulong) path.ptr, path.length).result;
}
