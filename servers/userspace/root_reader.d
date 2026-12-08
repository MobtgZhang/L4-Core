module servers.userspace.root_reader;

import abi.native;
import abi.root_reader;
import drivers.block.device : BlockDevice;
import runtime.native.syscall;
import servers.vfs.ext : ExtFilesystem;

private ulong takeCapability() @nogc nothrow
{
    while (true)
    {
        auto offered = invoke(Syscall.capTake);
        if (offered.result != -cast(long) Result.wouldBlock)
            return offered.result == 0 ? offered.word : 0;
        invoke(Syscall.yield_);
    }
}

private Result sectorRead(ulong selector, ulong sector, ubyte[] output) @nogc nothrow
{
    if (output.length != 512)
        return Result.invalid;
    auto result = invoke(Syscall.blockRead, selector, sector, cast(ulong) output.ptr).result;
    return cast(Result) -result;
}

private int serve() @nogc nothrow
{
    auto volume = takeCapability();
    auto sectors = invoke(Syscall.blockSectors, volume).result;
    if (sectors <= 0)
        return 1;
    ExtFilesystem filesystem;
    if (filesystem.mount(BlockDevice(volume, cast(ulong) sectors, &sectorRead)) != Result.ok)
        return 2;
    auto endpoint = takeCapability();
    if (!endpoint)
        return 3;
    while (true)
    {
        Message request, response;
        auto received = invokeMessage(Syscall.ipcReceiveMessage, endpoint, request);
        if (received.result != 0)
            return 4;
        if (!received.token)
            continue;
        bool stop = request.label == RootReader.stop && request.length == 0;
        auto result = Result.invalid;
        ulong pathBytes = request.words[1];
        if (stop)
            result = Result.ok;
        else if (request.label == RootReader.read && pathBytes && pathBytes <= rootReaderPathLimit
                && request.length == 2 + (pathBytes + 7) / 8)
        {
            auto path = (cast(const(char)*) &request.words[2])[0 .. pathBytes];
            auto output = (cast(ubyte*) &response.words[1])[0 .. rootReaderReadLimit];
            size_t count;
            result = filesystem.read(path, request.words[0], output, count);
            if (result == Result.ok)
            {
                response.words[0] = count;
                response.length = cast(uint)(1 + (count + 7) / 8);
            }
        }
        response.label = cast(uint) result;
        if (invokeMessage(Syscall.ipcReplyMessage, received.token, response).result != 0)
            return 5;
        if (stop)
            return 0;
    }
}

extern (C) void user_main(ulong taskId) @nogc nothrow
{
    invoke(Syscall.exit_, serve());
}
