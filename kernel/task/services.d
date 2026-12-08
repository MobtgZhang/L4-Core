module kernel.task.services;

import abi.native;
import drivers.block.device : BlockDevice;
import kernel.capability.space;
import kernel.memory.space;
import kernel.memory.virtual_ : MapFlags;
import servers.device_manager.service;
import servers.vfs.service;
import servers.vfs.session;
import servers.vfs.volume : Volume;
import kernel.system.identity : systemIdentity;

/** Native service boundary. User buffers are copied through owned physical
 * mappings before entering filesystem/driver code. Calls are serialized by
 * the execution lock with interrupts masked on the issuing CPU.
 */
struct KernelServices
{
    Vfs* filesystem;
    DeviceManager* devices;
    FileSessions files;
    private Volume rootVolume;

    Result attachRootVolume(BlockDevice device, ulong first, ulong sectors) @nogc nothrow
    {
        if (rootVolume.sectors || !sectors || sectors > long.max)
            return Result.invalid;
        return rootVolume.attach(device, first, sectors);
    }

    bool hasRootVolume() const @nogc nothrow
    {
        return rootVolume.sectors != 0;
    }

    private static long error(Result result) @nogc nothrow
    {
        return -cast(long) result;
    }

    long invoke(ulong owner, ref UserMemory memory, ref CapabilitySpace capabilities,
            ulong number, ulong first, ulong second, ulong third) @nogc nothrow
    {
        ulong address;
        Result result;
        switch (number)
        {
        case Syscall.uname:
            if (second != UtsName.sizeof || third)
                return error(Result.invalid);
            auto identity = systemIdentity();
            return error(memory.copyOut(first, (cast(const(ubyte)*) &identity)[0 .. UtsName.sizeof]));
        case Syscall.memoryReserve:
            if (second > uint.max || third)
                return error(Result.invalid);
            result = memory.reserve(first, cast(uint) second, address);
            return result == Result.ok ? cast(long) address : error(result);
        case Syscall.memoryRelease:
            return error(memory.release(first));
        case Syscall.memoryProtect:
            return second > uint.max ? error(Result.invalid) : error(memory.protect(first, cast(uint) second));
        default:
            break;
        }

        // Transfers are deliberately bounded. Preflight destination pages before
        // consuming a file offset or reading a device with destructive semantics.
        ubyte[512] buffer;
        size_t count;
        if (number == Syscall.blockSectors || number == Syscall.blockRead)
        {
            CapabilitySpace.Slot* capability;
            result = capabilities.lookup(first, Rights.read, capability);
            if (result != Result.ok)
                return error(result);
            if (capability.kind != ObjectKind.blockVolume || capability.object != 1)
                return error(Result.denied);
            if (number == Syscall.blockSectors)
                return second || third ? error(Result.invalid) : cast(long) rootVolume.sectors;
            if (second >= rootVolume.sectors)
                return error(Result.invalid);
            result = memory.validate(third, buffer.length, MapFlags.write);
            if (result == Result.ok)
                result = rootVolume.read(second * 512, buffer[]);
            if (result == Result.ok)
                result = memory.copyOut(third, buffer[]);
            return error(result);
        }
        if (number == Syscall.write || number == Syscall.deviceWrite || number == Syscall.deviceRead)
        {
            if (devices is null)
                return error(Result.unsupported);
            ulong selector = number == Syscall.write ? consoleCapability : first;
            ulong pointer = number == Syscall.write ? first : second;
            ulong bytes = number == Syscall.write ? second : third;
            uint rights = number == Syscall.deviceRead ? Rights.read : Rights.write;
            CapabilitySpace.Slot* capability;
            result = capabilities.lookup(selector, rights, capability);
            if (result != Result.ok)
                return error(result);
            if (capability.kind != ObjectKind.device || capability.object > uint.max)
                return error(Result.denied);
            if (bytes > buffer.length)
                return error(Result.invalid);
            auto transfer = buffer[0 .. cast(size_t) bytes];
            if (number == Syscall.deviceRead)
            {
                result = memory.validate(pointer, bytes, MapFlags.write);
                if (result == Result.ok)
                    result = devices.read(cast(uint) capability.object, systemDeviceOwner, 0, transfer, count);
                if (result == Result.ok)
                    result = memory.copyOut(pointer, transfer[0 .. count]);
            }
            else
            {
                result = memory.copyIn(pointer, transfer);
                if (result == Result.ok)
                    result = devices.write(cast(uint) capability.object, systemDeviceOwner, 0, transfer, count);
            }
            return result == Result.ok ? cast(long) count : error(result);
        }
        if (filesystem is null)
            return error(Result.unsupported);
        switch (number)
        {
        case Syscall.fileOpen, Syscall.fileCreate, Syscall.fileRemove:
            if (!second || second >= 128)
                return error(Result.invalid);
            result = memory.copyIn(first, buffer[0 .. cast(size_t) second]);
            if (result != Result.ok)
                return error(result);
            auto path = cast(const(char)[]) buffer[0 .. cast(size_t) second];
            if (number == Syscall.fileRemove)
                return error(files.remove(*filesystem, path));
            if (number == Syscall.fileCreate)
            {
                if (third != NodeKind.file && third != NodeKind.directory)
                    return error(Result.invalid);
                return error(filesystem.create(path, cast(NodeKind) third));
            }
            if (third > uint.max)
                return error(Result.invalid);
            result = files.open(*filesystem, owner, path, cast(uint) third, address);
            return result == Result.ok ? cast(long) address : error(result);
        case Syscall.fileRead:
            if (third > buffer.length)
                return error(Result.invalid);
            result = memory.validate(second, third, MapFlags.write);
            if (result == Result.ok)
                result = files.read(*filesystem, owner, first, buffer[0 .. cast(size_t) third], count);
            if (result == Result.ok)
                result = memory.copyOut(second, buffer[0 .. count]);
            return result == Result.ok ? cast(long) count : error(result);
        case Syscall.fileWrite:
            if (third > buffer.length)
                return error(Result.invalid);
            result = memory.copyIn(second, buffer[0 .. cast(size_t) third]);
            if (result == Result.ok)
                result = files.write(*filesystem, owner, first, buffer[0 .. cast(size_t) third], count);
            return result == Result.ok ? cast(long) count : error(result);
        case Syscall.fileSeek:
            return error(files.seek(owner, first, second));
        case Syscall.fileSize:
            if (second || third)
                return error(Result.invalid);
            result = files.fileSize(*filesystem, owner, first, address);
            if (result != Result.ok)
                return error(result);
            return address <= long.max ? cast(long) address : error(Result.overflow);
        case Syscall.fileSeekEnd:
            return error(third ? Result.invalid : files.seekEnd(*filesystem, owner, first, cast(long) second));
        case Syscall.fileClose:
            return error(files.close(*filesystem, owner, first));
        default:
            return error(Result.unsupported);
        }
    }

    void closeOwner(ulong owner) @nogc nothrow
    {
        if (filesystem !is null)
            files.closeOwner(*filesystem, owner);
        if (devices !is null)
            devices.stopOwner(owner);
    }
}

__gshared KernelServices systemServices;
