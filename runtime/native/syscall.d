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

Reply invoke(Syscall operation, ulong first = 0, ulong second = 0,
        ulong third = 0) @nogc nothrow
{
    Reply reply;
    reply.result = native_invoke(operation, first, second, third, &reply.word, &reply.token);
    return reply;
}

long write(scope const(char)[] message) @nogc nothrow
{
    return invoke(Syscall.write, cast(ulong) message.ptr, message.length).result;
}
