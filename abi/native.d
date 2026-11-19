module abi.native;

enum uint nativeAbiVersion = 1;
enum Result : int
{
    ok,
    invalid,
    exhausted,
    denied,
    stale,
    busy,
    notFound,
    unsupported,
    wouldBlock,
    overflow,
    io,
    cancelled
}

enum ObjectKind : ubyte
{
    none,
    task,
    thread,
    endpoint,
    frame,
    irq,
    device,
    factory
}

enum Rights : uint
{
    read = 1,
    write = 2,
    execute = 4,
    grant = 8,
    control = 16,
    all = 31
}

enum Syscall : ulong
{
    yield_,
    write,
    exit_,
    abiVersion,
    ipcSend,
    ipcReceive,
    ipcCall,
    ipcReply,
    capDerive,
    capRevoke
}

struct Message
{
    uint length;
    uint label;
    ulong[8] words;
}

static assert(Message.sizeof == 72);
