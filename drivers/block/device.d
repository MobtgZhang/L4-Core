module drivers.block.device;

import abi.native;

alias ReadSector = Result function(ulong context, ulong sector, ubyte[] output) @nogc nothrow;
alias WriteSector = Result function(ulong context, ulong sector, const(ubyte)[] input) @nogc nothrow;
alias FlushSectors = Result function(ulong context) @nogc nothrow;

/// Sector IO contract shared by filesystems and storage drivers. Sector size is 512.
struct BlockDevice
{
    ulong context;
    ulong sectors;
    ReadSector readSector;
    WriteSector writeSector;
    FlushSectors flushSectors;

    Result read(ulong sector, ubyte[] output) @nogc nothrow
    {
        if (sector >= sectors || output.length != 512)
            return Result.invalid;
        return readSector is null ? Result.unsupported : readSector(context, sector, output);
    }

    Result write(ulong sector, const(ubyte)[] input) @nogc nothrow
    {
        if (sector >= sectors || input.length != 512)
            return Result.invalid;
        return writeSector is null ? Result.unsupported : writeSector(context, sector, input);
    }

    Result flush() @nogc nothrow
    {
        return flushSectors is null ? Result.unsupported : flushSectors(context);
    }
}
