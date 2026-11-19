module boot.uefi.protocol;

alias Status = ulong;
enum Status success = 0;
enum Status errorBit = 1UL << 63;
enum Status invalidParameter = errorBit | 2;
enum Status bufferTooSmall = errorBit | 5;
enum Status notReady = errorBit | 6;
enum Status unsupported = errorBit | 3;
enum Status deviceError = errorBit | 7;

/// Slots after EFI_BOOT_SERVICES.Hdr, in UEFI specification order.
/// Named slots keep the firmware ABI visible at each call site.
enum BootService : size_t
{
    allocatePages = 2,
    getMemoryMap = 4,
    allocatePool = 5,
    freePool = 6,
    createEvent = 7,
    setTimer = 8,
    waitForEvent = 9,
    closeEvent = 11,
    checkEvent = 12,
    installProtocolInterface = 13,
    handleProtocol = 16,
    exitBootServices = 26,
    stall = 28,
    setWatchdogTimer = 29,
    locateProtocol = 37
}
struct Guid
{
    uint a;
    ushort b, c;
    ubyte[8] d;
}

enum loadedImageGuid = Guid(0x5b1b31a1, 0x9562, 0x11d2, [
        0x8e, 0x3f, 0, 0xa0, 0xc9, 0x69, 0x72, 0x3b
]);
enum fileSystemGuid = Guid(0x964e5b22, 0x6459, 0x11d2, [0x8e, 0x39, 0, 0xa0, 0xc9, 0x69, 0x72, 0x3b]);
enum acpiGuid = Guid(0x8868e871, 0xe4f1, 0x11d3, [0xbc, 0x22, 0, 0x80, 0xc7, 0x3c, 0x88, 0x81]);
enum dtbGuid = Guid(0xb1b621d5, 0xf19c, 0x41a5, [0x83, 0x0b, 0xd9, 0x15, 0x2c, 0x69, 0xaa, 0xe0]);
enum gopGuid = Guid(0x9042a9de, 0x23dc, 0x4a38, [0x96, 0xfb, 0x7a, 0xde, 0xd0, 0x80, 0x51, 0x6a]);
struct Header
{
    ulong signature;
    uint revision, size, crc, reserved;
}

struct BootServices
{
    Header header;
    void*[44] f;
}

struct ConfigurationTable
{
    Guid guid;
    void* table;
}

struct SystemTable
{
    Header header;
    wchar* vendor;
    uint revision;
    void* consoleInHandle;
    Input* input;
    void* consoleOutHandle;
    Output* output;
    void* stderrHandle;
    Output* stderrOutput;
    void* runtime;
    BootServices* boot;
    ulong tableCount;
    ConfigurationTable* tables;
}

struct Input
{
    void* reset;
    void* read;
    void* waitEvent;
}

struct Output
{
    void* reset;
    void* print;
    void* test;
    void* query;
    void* setMode;
    void* setAttribute;
    void* clear;
    void* setCursor;
    void* enableCursor;
    void* mode;
}

struct Key
{
    ushort scan;
    wchar unicode;
}

struct LoadedImage
{
    uint revision;
    void* parent;
    SystemTable* system;
    void* device;
    void* path;
    void* reserved;
    uint optionsSize;
    void* options;
    void* imageBase;
    ulong imageSize;
    uint codeType, dataType;
    void* unload;
}

struct FileSystem
{
    ulong revision;
    void* openVolume;
}

struct File
{
    ulong revision;
    void* open;
    void* close;
    void* delete_;
    void* read;
    void* write;
    void* getPosition;
    void* setPosition;
    void* getInfo;
}

struct Descriptor
{
    uint type;
    uint pad;
    ulong physical, virtual_, pages, attributes;
}

struct GraphicsInfo
{
    uint version_, width, height, pixelFormat;
    uint[4] masks;
    uint stride;
}

struct GraphicsMode
{
    uint maxMode, mode;
    GraphicsInfo* info;
    ulong infoSize, framebuffer, framebufferSize;
}

struct Graphics
{
    void* query;
    void* setMode;
    void* blt;
    GraphicsMode* mode;
}

static assert(SystemTable.boot.offsetof == 96);
static assert(Descriptor.sizeof == 40);
static assert(LoadedImage.device.offsetof == 24);
static assert(GraphicsInfo.sizeof == 36);
static assert(GraphicsMode.sizeof == 40);
static assert(Graphics.mode.offsetof == 24);
static assert(BootServices.f.offsetof == 24);

public import arch.efi : call;
