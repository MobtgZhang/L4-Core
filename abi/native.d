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
    capRevoke,
    memoryReserve,
    memoryRelease,
    memoryProtect,
    fileOpen,
    fileRead,
    fileWrite,
    fileSeek,
    fileClose,
    fileCreate,
    fileRemove,
    deviceRead,
    deviceWrite,
    uname,
    processSpawn,
    processWait,
    pagerPoll,
    pagerResolve,
    capOffer,
    capTake
}

/// Fixed native wire layout. Every field is an ASCII, NUL-terminated string.
/// This follows the familiar uname field names without claiming a Linux ABI.
struct UtsName
{
    char[65] sysname, nodename, release, version_, machine;
}

static assert(UtsName.sizeof == 325);

/// Drivers are owned by the system service, independently of client lifetimes.
enum ulong systemDeviceOwner = ulong.max;
enum ulong consoleCapability = 0x1_0000_0002UL;
enum ulong bootstrapFactoryCapability = 0x1_0000_0003UL;

/// Anonymous memory is readable, optionally writable, and never executable.
enum MemoryAccess : uint { read = 1, write = 2, execute = 4 }
enum FileMode : uint { read = 1, write = 2 }

struct Message
{
    uint length;
    uint label;
    ulong[8] words;
}

static assert(Message.sizeof == 72);
