module servers.storage.service;

import abi.native;
import drivers.block.device;
import drivers.virtio.block;
import kernel.memory.physical;
import servers.device_manager.service;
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

    Result initialize(ref PhysicalAllocator allocator, ref DeviceManager manager,
            ref Vfs root) @nogc nothrow
    {
        if (this.manager !is null)
            return Result.busy;
        auto result = transport.initialize(allocator, 1);
        if (result != Result.ok)
            return result;
        if (transport.capacity > ulong.max / 512)
            return Result.unsupported;
        Resource[5] resources = [
            Resource(ResourceKind.mmio, cast(ulong) transport.common, 56),
            Resource(ResourceKind.mmio, cast(ulong) transport.notify, 2),
            Resource(ResourceKind.mmio, transport.configuration, 8),
            Resource(ResourceKind.dma, cast(ulong) transport.descriptors, 8192),
            Resource(ResourceKind.dma, cast(ulong) transport.request, 4096)
        ];
        result = manager.register_(deviceId, resources[], &readBytes, &writeBytes, cast(ulong)&transport);
        if (result != Result.ok)
            return result;
        result = manager.bind(deviceId, systemDeviceOwner);
        if (result != Result.ok)
            return result;
        this.manager = &manager;
        return root.mountRoot(interface_());
    }

    BlockDevice interface_() @nogc nothrow
    {
        return BlockDevice(cast(ulong)&this, transport.capacity, &readSector, &writeSector);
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
