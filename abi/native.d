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
    factory,
    blockVolume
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
    capTake,
    fileSize,
    fileSeekEnd,
    processCancel,
    pagerWait,
    pagerSupply,
    pagerBind,
    cpuAffinity,
    frameSnapshot,
    pagerSupplyFrame,
    ipcSendMessage,
    ipcReceiveMessage,
    ipcCallMessage,
    ipcReplyMessage,
    frameMap,
    frameUnmap,
    endpointCreate,
    irqWait,
    irqRearm,
    blockSectors,
    blockRead,
    pagerReject
}

static assert(Syscall.fileSize == 29 && Syscall.fileSeekEnd == 30 && Syscall.processCancel == 31);
static assert(Syscall.pagerWait == 32 && Syscall.pagerSupply == 33);
static assert(Syscall.pagerBind == 34 && Syscall.cpuAffinity == 35);
static assert(Syscall.frameSnapshot == 36 && Syscall.pagerSupplyFrame == 37);
static assert(Syscall.ipcSendMessage == 38 && Syscall.ipcReplyMessage == 41);
static assert(Syscall.frameMap == 42 && Syscall.frameUnmap == 43);
static assert(Syscall.endpointCreate == 44);
static assert(Syscall.irqWait == 45 && Syscall.irqRearm == 46);
static assert(Syscall.blockSectors == 47 && Syscall.blockRead == 48);
static assert(Syscall.pagerReject == 49);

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
enum ulong bootstrapStorageIrqCapability = 0x1_0000_0004UL;
enum ulong bootstrapRootVolumeCapability = 0x1_0000_0005UL;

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
