module servers.storage.service;

import abi.native;
import drivers.block.device;
import drivers.pci.device : findVirtioBlock, PciDevice;
import drivers.virtio.block;
import kernel.memory.physical;
import kernel.task.image : stageUserImage;
import servers.device_manager.service;
import servers.storage.partition;
import servers.vfs.disk : DiskFilesystem, FilesystemKind;
import servers.vfs.service;

/** Persistent storage ownership. The driver, DMA pages and callbacks outlive
 * every mount. Filesystem sector requests pass through the same owner checks
 * as other managed devices. No raw-disk capability is given to initial clients.
 * The bootstrap transport is serialized on the boot CPU and uses polling.
 */
struct StorageService
{
    enum uint deviceId = 2;
    VirtioBlock transport;
    private DeviceManager* manager;
    PartitionTable partitions;
    Partition rootPartition;
    uint discardedCandidates;

    Result initialize(ref PhysicalAllocator allocator, ref DeviceManager manager,
            ref Vfs root) @nogc nothrow
    {
        if (this.manager !is null)
            return Result.busy;
        transport.initializationPhase = "PCI root discovery";
        for (uint ordinal; ordinal < 16; ++ordinal)
        {
            PciDevice candidate;
            auto result = findVirtioBlock(ordinal, candidate);
            if (result != Result.ok)
                return result;
            result = transport.initialize(allocator, candidate);
            if (result == Result.ok)
                result = probeRoot(transport.interface_());
            if (result == Result.ok)
                return bindRoot(manager, root);
            auto resetResult = transport.reset(allocator);
            if (resetResult != Result.ok)
                return resetResult;
            if (result == Result.exhausted)
                return result;
            ++discardedCandidates;
            transport.initializationPhase = "PCI root discovery";
        }
        return Result.notFound;
    }

    private Result bindRoot(ref DeviceManager manager, ref Vfs root) @nogc nothrow
    {
        auto result = transport.retainRegisters();
        if (result != Result.ok)
            return result;
        Resource[5] resources = [
            Resource(ResourceKind.mmio, cast(ulong) transport.common, 56),
            Resource(ResourceKind.mmio, cast(ulong) transport.notify, 2),
            Resource(ResourceKind.mmio, transport.configuration, 8),
            Resource(ResourceKind.dma, cast(ulong) transport.descriptors, 8192),
            Resource(ResourceKind.dma, cast(ulong) transport.request, 4096)
        ];
        result = manager.register_(deviceId, resources[], &readBytes, &writeBytes, cast(ulong)&transport, &flushBytes);
        if (result != Result.ok)
            return result;
        result = manager.bind(deviceId, systemDeviceOwner);
        if (result != Result.ok)
            return result;
        this.manager = &manager;
        auto device = interface_();
        result = rootPartition.sectors ? root.mountRootPartition(device, rootPartition) : root.mountRoot(device);
        if (result != Result.ok)
            return result;
        Partition data;
        foreach (ref partition; partitions.partitions[0 .. partitions.count])
            if (partition.typeGuid == persistentDataGuid)
            {
                if (data.sectors)
                    return Result.invalid;
                data = partition;
            }
        if (!data.sectors)
            return Result.ok;
        transport.initializationPhase = "persistent data volume";
        return root.mountPersistent(device, data);
    }

    private Result probeRoot(BlockDevice device) @nogc nothrow
    {
        transport.initializationPhase = "bootable EXT root probe";
        rootPartition = Partition.init;
        auto result = partitions.discover(device);
        if (result != Result.ok && !(result == Result.notFound && partitions.scheme == PartitionScheme.none))
            return result;
        foreach (ref partition; partitions.partitions[0 .. partitions.count])
            if (partition.typeGuid == linuxFilesystemGuid || partition.type == 0x83)
            {
                if (rootPartition.sectors)
                    return Result.invalid;
                rootPartition = partition;
            }
        if (!rootPartition.sectors && partitions.scheme != PartitionScheme.none)
            return Result.notFound;
        DiskFilesystem fs;
        result = fs.mount(device, rootPartition.first, rootPartition.sectors);
        if (result != Result.ok)
            return result;
        if (fs.kind != FilesystemKind.ext2 && fs.kind != FilesystemKind.ext3 && fs.kind != FilesystemKind.ext4)
            return Result.unsupported;
        return stageUserImage(&fs.read, "/boot/init.elf");
    }

    BlockDevice interface_() @nogc nothrow
    {
        return BlockDevice(cast(ulong)&this, transport.capacity, &readSector, &writeSector, &flushSectors);
    }

    private static Result flushBytes(ulong context) @nogc nothrow
    {
        return (cast(VirtioBlock*) context).interface_().flush();
    }

    private static Result flushSectors(ulong context) @nogc nothrow
    {
        auto service = cast(StorageService*) context;
        return service.manager is null ? Result.invalid : service.manager.flush(deviceId, systemDeviceOwner);
    }

    private static Result readBytes(ulong context, ulong offset, ubyte[] output,
            out size_t count) @nogc nothrow
    {
        count = 0;
        if ((offset & 511) || output.length != 512)
            return Result.invalid;
        auto driver = cast(VirtioBlock*) context;
        auto result = driver.interface_().read(offset / 512, output);
        if (result == Result.ok)
            count = 512;
        return result;
    }

    private static Result writeBytes(ulong context, ulong offset, const(ubyte)[] input,
            out size_t count) @nogc nothrow
    {
        count = 0;
        if ((offset & 511) || input.length != 512)
            return Result.invalid;
        auto driver = cast(VirtioBlock*) context;
        auto result = driver.interface_().write(offset / 512, input);
        if (result == Result.ok)
            count = 512;
        return result;
    }

    private static Result readSector(ulong context, ulong sector, ubyte[] output) @nogc nothrow
    {
        auto service = cast(StorageService*) context;
        if (service.manager is null || sector > ulong.max / 512)
            return Result.invalid;
        size_t count;
        auto result = service.manager.read(deviceId, systemDeviceOwner, sector * 512, output, count);
        return result == Result.ok && count != output.length ? Result.io : result;
    }

    private static Result writeSector(ulong context, ulong sector, const(ubyte)[] input) @nogc nothrow
    {
        auto service = cast(StorageService*) context;
        if (service.manager is null || sector > ulong.max / 512)
            return Result.invalid;
        size_t count;
        auto result = service.manager.write(deviceId, systemDeviceOwner, sector * 512, input, count);
        return result == Result.ok && count != input.length ? Result.io : result;
    }
}
