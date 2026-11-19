module tests.fat16;

import abi.native;
import drivers.block.device;
import servers.vfs.fat16;

private __gshared uint fault;

private void put16(ubyte[] bytes, size_t offset, uint value) @nogc nothrow
{
    bytes[offset] = cast(ubyte) value;
    bytes[offset + 1] = cast(ubyte)(value >> 8);
}

// A sparse synthetic disk keeps the test small while still exercising real BPB,
// directory and fragmented FAT chains. Only metadata and two data sectors exist.
private Result readSector(ulong context, ulong sector, ubyte[] output) @nogc nothrow
{
    output[] = 0;
    if (sector == 0)
    {
        put16(output, 11, 512);
        output[13] = fault == 1 ? 3 : 1;
        put16(output, 14, 1);
        output[16] = 1;
        put16(output, 17, 16);
        put16(output, 19, 4200);
        put16(output, 22, 17);
        output[510] = 0x55;
        output[511] = 0xaa;
    }
    else if (sector == 1)
    {
        put16(output, 4, fault == 2 ? 0xffff : 4);
        put16(output, 8, fault == 3 ? 2 : 0xffff);
    }
    else if (sector == 18)
    {
        output[0 .. 11] = cast(const(ubyte)[]) "README  TXT";
        output[11] = 0x20;
        put16(output, 26, 2);
        put16(output, 28, 700);
    }
    else if (sector == 19)
        output[] = 'A';
    else if (sector == 21)
    {
        if (fault == 4)
            return Result.io;
        output[] = 'B';
    }
    return Result.ok;
}

uint fat16Contracts(void function(const(char)[]) @nogc nothrow report) @nogc nothrow
{
    uint failures;
    void check(bool condition, const(char)[] message) @nogc nothrow
    {
        if (!condition)
        {
            ++failures;
            report(message);
        }
    }

    fault = 0;
    BlockDevice disk = BlockDevice(0, 4200, &readSector, null);
    Fat16 volume;
    check(volume.mount(disk) == Result.ok, "FAIL FAT16 mount");
    ubyte[800] output;
    size_t count;
    check(volume.read("readme.txt", 0, output[], count) == Result.ok && count == 700
            && output[0] == 'A' && output[511] == 'A' && output[512] == 'B'
            && output[699] == 'B', "FAIL FAT16 fragmented file");
    check(volume.read("README.TXT", 500, output[0 .. 32], count) == Result.ok
            && count == 32 && output[11] == 'A' && output[12] == 'B', "FAIL FAT16 offset crossing cluster");
    check(volume.read("README.TXT", ulong.max, output[], count) == Result.ok
            && count == 0, "FAIL FAT16 EOF offset overflow");
    check(volume.read("MISSING.TXT", 0, output[], count) == Result.notFound,
            "FAIL FAT16 missing file");
    check(volume.read("../README", 0, output[], count) == Result.invalid,
            "FAIL FAT16 traversal");
    check(disk.write(0, output[0 .. 512]) == Result.unsupported,
            "FAIL block read-only callback");
    fault = 2;
    check(volume.read("README.TXT", 0, output[], count) == Result.invalid && count == 0,
            "FAIL FAT16 truncated chain");
    fault = 3;
    check(volume.read("README.TXT", 0, output[], count) == Result.invalid && count == 0,
            "FAIL FAT16 cyclic chain");
    fault = 4;
    check(volume.read("README.TXT", 0, output[], count) == Result.io && count == 512,
            "FAIL FAT16 media error counted prefix");
    fault = 1;
    check(volume.mount(disk) == Result.invalid
            && volume.read("README.TXT", 0, output[], count) == Result.invalid,
            "FAIL FAT16 failed remount discards previous volume");
    fault = 0;
    disk.sectors = 4199;
    check(volume.mount(disk) == Result.invalid, "FAIL FAT16 volume exceeds disk");
    if (failures == 0)
        report("PASS FAT16 malformed metadata and fragmented read contracts");
    return failures;
}
