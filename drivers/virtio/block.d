module drivers.virtio.block;

import abi.native;
import arch.clock : readCounter, counterFrequency;
import arch.target : bootstrapRamCeiling;
version (X86_64)
    import arch.target : bootstrapUserBase, userAddressLimit;
import drivers.block.device;
import drivers.pci.device;
import drivers.virtio.queue : Descriptor, UsedElement;
import kernel.memory.physical;
import kernel.memory.device : retainDeviceWindow;
import core.atomic : atomicFence, MemoryOrder;
import core.volatile : volatileLoad, volatileStore;

private struct RequestHeader
{
    uint type, reserved;
    ulong sector;
}

/**
 * Modern VirtIO PCI block driver for coherent, identity-addressed DMA.
 *
 * One request may be in flight. Queue 0 uses a header, one 512-byte data buffer
 * and a status byte. PCI discovery/firmware BAR assignment happens before the
 * kernel replaces firmware mappings. Bootstrap polls the queue before optional
 * MSI-X setup. Device-managed buffers remain reserved on an IO timeout.
 */
struct VirtioBlock
{
    private enum RequestType : uint { read = 0, write = 1, flush = 4 }
    private enum Register : uint
    {
        deviceFeatureSelect = 0,
        deviceFeature = 4,
        driverFeatureSelect = 8,
        driverFeature = 12,
        deviceStatus = 20,
        configurationGeneration = 21,
        queueSelect = 22,
        queueSize = 24,
        queueVector = 26,
        queueEnable = 28,
        queueNotifyOffset = 30,
        queueDescriptors = 32,
        queueDriver = 40,
        queueDevice = 48
    }

    private enum ubyte acknowledged = 1;
    private enum ubyte driverPresent = 2;
    private enum ubyte driverReady = 4;
    private enum ubyte featuresAccepted = 8;
    private enum uint readOnlyFeature = 1U << 5;
    private enum uint flushFeature = 1U << 9;
    private enum uint queueLength = 8;

    const(char)[] initializationPhase;
    ubyte* common;
    ushort* notify;
    ulong configuration;
    ulong capacity;
    uint pciFunction;
    Descriptor* descriptors;
    ushort* available;
    ushort* used;
    RequestHeader* request;
    ubyte* data;
    ubyte* status;
    ushort submitted, consumed;
    bool readOnly, flushSupported, failed;
    private bool deviceStarted;
    private uint originalCommand;
    version (X86_64)
    {
        private uint msixCapability;
        private uint* msixEntry;
        private ushort usedAtArm;
    }
    uint lastDeviceLength;
    ubyte lastDeviceStatus;
    ushort lastUsedIndex;
    uint lastDeviceId;

    private T load(T)(uint offset) @nogc nothrow
    {
        return volatileLoad(cast(T*)(common + offset));
    }

    private void store(T)(uint offset, T value) @nogc nothrow
    {
        volatileStore(cast(T*)(common + offset), value);
    }

    Result initialize(ref PhysicalAllocator allocator, PciDevice device) @nogc nothrow
    {
        // Reinitialization would discard buffers still reachable by DMA.
        if (common !is null)
            return Result.busy;
        this = VirtioBlock.init;
        initializationPhase = "PCI capabilities";
        pciFunction = device.functionId;
        if (!(device.read(4) & (1U << 20)))
            return Result.unsupported; // PCI Status.CapabilitiesList.

        uint capability = device.read(0x34) & 0xfc;
        ulong notificationBase;
        uint multiplier, commonBytes, notifyBytes, configBytes;
        bool[256] visited;
        for (uint steps; capability != 0 && steps < 48; ++steps)
        {
            if (capability < 0x40 || capability > 0xfc || visited[capability])
                return Result.invalid;
            visited[capability] = true;
            uint header = device.read(capability);
            version (X86_64)
                if ((header & 0xff) == 0x11 && capability <= 0xf4)
                    msixCapability = capability;
            if ((header & 0xff) == 9 && ((header >> 16) & 0xff) >= 16)
            {
                if (capability > 0xf0)
                    return Result.invalid;
                uint kind = header >> 24;
                // PCI_CFG access (type 5) and optional shared-memory capabilities
                // are not MMIO regions used by this transport. Their BAR fields
                // may be unconfigured and must not be treated as required BARs.
                if (kind != 1 && kind != 2 && kind != 4)
                {
                    capability = (header >> 8) & 0xfc;
                    continue;
                }
                uint bar = device.read(capability + 4) & 0xff;
                uint offset = device.read(capability + 8);
                uint length = device.read(capability + 12);
                ulong base = device.memoryBar(bar);
                if (!base || base > ulong.max - offset || base + offset > ulong.max - length)
                    return Result.invalid;
                if (kind == 1)
                {
                    if (common !is null)
                        return Result.invalid;
                    common = cast(ubyte*)(base + offset);
                    commonBytes = length;
                }
                if (kind == 2)
                {
                    if (notificationBase || ((header >> 16) & 0xff) < 20 || capability > 0xec)
                        return Result.invalid;
                    notificationBase = base + offset;
                    notifyBytes = length;
                    multiplier = device.read(capability + 16);
                }
                if (kind == 4)
                {
                    if (configuration)
                        return Result.invalid;
                    configuration = base + offset;
                    configBytes = length;
                }
            }
            capability = (header >> 8) & 0xfc;
        }
        if (capability != 0 || common is null || commonBytes < 56
                || notificationBase == 0 || configuration == 0 || configBytes < 8
                || (cast(ulong) common & 7) || (notificationBase & 1) || (configuration & 3))
            return Result.unsupported;
        initializationPhase = "device reset";
        originalCommand = device.command();
        auto pollingCommand = (originalCommand | PciDevice.memorySpace | PciDevice.disableIntx) & ~PciDevice.busMaster;
        device.setCommand(pollingCommand);
        deviceStarted = true;
        store!ubyte(Register.deviceStatus, 0);
        uint resetPoll;
        while (load!ubyte(Register.deviceStatus) != 0)
            if (++resetPoll == 100_000)
                return Result.io;
        initializationPhase = "feature negotiation";
        store!ubyte(Register.deviceStatus, acknowledged | driverPresent); // ACKNOWLEDGE | DRIVER.
        store!uint(Register.deviceFeatureSelect, 1);
        if (!(load!uint(Register.deviceFeature) & 1))
            return Result.unsupported; // VIRTIO_F_VERSION_1 is mandatory.
        store!uint(Register.deviceFeatureSelect, 0);
        uint features = load!uint(Register.deviceFeature) & (readOnlyFeature | flushFeature);
        readOnly = (features & readOnlyFeature) != 0;
        flushSupported = (features & flushFeature) != 0;
        store!uint(Register.driverFeatureSelect, 0);
        store!uint(Register.driverFeature, features);
        store!uint(Register.driverFeatureSelect, 1);
        store!uint(Register.driverFeature, 1);
        store!ubyte(Register.deviceStatus, acknowledged | driverPresent | featuresAccepted); // FEATURES_OK.
        if (!(load!ubyte(Register.deviceStatus) & featuresAccepted))
            return Result.unsupported;

        initializationPhase = "queue setup";
        store!ushort(Register.queueSelect, 0);
        if (load!ushort(Register.queueSize) < 8 || load!ushort(Register.queueEnable) != 0)
            return Result.unsupported;
        store!ushort(Register.queueSize, 8);
        ulong notifyOffset = cast(ulong) load!ushort(Register.queueNotifyOffset) * multiplier;
        if (notifyOffset > notifyBytes || notifyBytes - notifyOffset < 2)
            return Result.invalid;
        notify = cast(ushort*)(notificationBase + notifyOffset);

        initializationPhase = "capacity snapshot";
        bool stable;
        foreach (attempt; 0 .. 1000)
        {
            ubyte generation = load!ubyte(Register.configurationGeneration);
            uint low = volatileLoad(cast(uint*) configuration);
            uint high = volatileLoad(cast(uint*)(configuration + 4));
            if (generation == load!ubyte(Register.configurationGeneration))
            {
                capacity = low | cast(ulong) high << 32;
                stable = true;
                break;
            }
        }
        if (!stable)
            return Result.io;
        if (!capacity || capacity > ulong.max / 512)
            return Result.invalid;

        initializationPhase = "queue backing";
        ulong queueMemory, requestMemory;
        if (allocator.allocate(2, queueMemory, 4096, bootstrapRamCeiling) != Result.ok)
            return Result.exhausted;
        if (allocator.allocate(1, requestMemory, 4096, bootstrapRamCeiling) != Result.ok)
        {
            allocator.release(queueMemory, 2);
            return Result.exhausted;
        }
        (cast(ubyte*) queueMemory)[0 .. 8192] = 0;
        (cast(ubyte*) requestMemory)[0 .. 4096] = 0;
        descriptors = cast(Descriptor*) queueMemory;
        available = cast(ushort*)(queueMemory + 128);
        used = cast(ushort*)(queueMemory + 4096);
        available[0] = 1; // VIRTQ_AVAIL_F_NO_INTERRUPT.
        request = cast(RequestHeader*) requestMemory;
        data = cast(ubyte*)(requestMemory + 64);
        status = cast(ubyte*)(requestMemory + 1024);
        store!ulong(Register.queueDescriptors, queueMemory);
        store!ulong(Register.queueDriver, cast(ulong) available);
        store!ulong(Register.queueDevice, cast(ulong) used);
        store!ushort(Register.queueEnable, 1);
        atomicFence!(MemoryOrder.seq)();
        device.setCommand(pollingCommand | PciDevice.busMaster);
        store!ubyte(Register.deviceStatus, acknowledged | driverPresent | featuresAccepted | driverReady);
        return Result.ok;
    }

    Result retainRegisters() @nogc nothrow
    {
        if (retainDeviceWindow(cast(ulong) common, 56) != Result.ok
                || retainDeviceWindow(cast(ulong) notify, 2) != Result.ok
                || retainDeviceWindow(configuration, 8) != Result.ok)
            return Result.exhausted;
        return Result.ok;
    }

    version (X86_64)
    {
        Result configureQueueInterrupt(uint apicId, uint vector) @nogc nothrow
        {
            if (msixEntry !is null || submitted != consumed)
                return Result.busy;
            if (!msixCapability || apicId >= 255 || vector < 32 || vector >= 255)
                return Result.unsupported;
            auto device = PciDevice(pciFunction);
            uint table = device.read(msixCapability + 4);
            ulong base = device.memoryBar(table & 7);
            ulong offset = table & ~7U;
            if (!base || base > ulong.max - offset || base + offset > userAddressLimit - 16)
                return Result.unsupported;
            ulong address = base + offset;
            if (address < bootstrapUserBase + (1UL << 30) && address + 16 > bootstrapUserBase)
                return Result.unsupported;
            auto result = retainDeviceWindow(address, 16);
            if (result != Result.ok)
                return result;
            uint control = device.read(msixCapability);
            enum uint enabled = 1U << 31, functionMask = 1U << 30;
            device.write(msixCapability, control | enabled | functionMask);
            auto entry = cast(uint*) address;
            volatileStore(entry + 3, 1U);
            volatileStore(entry, 0xfee0_0000U | (apicId << 12));
            volatileStore(entry + 1, 0U);
            volatileStore(entry + 2, vector);
            cast(void) volatileLoad(entry + 3);
            store!ushort(Register.queueSelect, 0);
            store!ushort(Register.queueVector, 0);
            if (load!ushort(Register.queueVector) != 0)
            {
                device.write(msixCapability, control);
                return Result.unsupported;
            }
            device.write(msixCapability, (control | enabled) & ~functionMask);
            msixEntry = entry;
            return Result.ok;
        }

        void setQueueInterrupt(bool enable) @nogc nothrow
        {
            if (enable)
                usedAtArm = volatileLoad(used + 1);
            volatileStore(available, cast(ushort)(enable ? 0 : 1));
            atomicFence!(MemoryOrder.seq)();
            volatileStore(msixEntry + 3, enable ? 0U : 1U);
            cast(void) volatileLoad(msixEntry + 3);
        }

        bool hasQueueInterrupt() @nogc nothrow
        {
            return msixEntry !is null && volatileLoad(msixEntry + 3) == 0
                && volatileLoad(used + 1) != usedAtArm;
        }
    }

    Result reset(ref PhysicalAllocator allocator) @nogc nothrow
    {
        if (deviceStarted)
        {
            store!ubyte(Register.deviceStatus, 0);
            uint resetPoll;
            while (load!ubyte(Register.deviceStatus) != 0)
                if (++resetPoll == 100_000)
                    return Result.io;
            auto device = PciDevice(pciFunction);
            device.setCommand(originalCommand & ~PciDevice.busMaster);
            if (device.command() & PciDevice.busMaster)
                return Result.io;
            deviceStarted = false;
        }
        if (request !is null)
        {
            auto result = allocator.release(cast(ulong) request, 1);
            if (result != Result.ok)
                return result;
            request = null;
        }
        if (descriptors !is null)
        {
            auto result = allocator.release(cast(ulong) descriptors, 2);
            if (result != Result.ok)
                return result;
        }
        this = VirtioBlock.init;
        return Result.ok;
    }

    private Result transfer(ulong sector, RequestType type) @nogc nothrow
    {
        if (failed)
            return Result.io;
        if (type != RequestType.flush && sector >= capacity)
            return Result.invalid;
        if (type == RequestType.write && readOnly)
            return Result.denied;
        volatileStore(&request.type, cast(uint) type);
        volatileStore(&request.reserved, 0U);
        volatileStore(&request.sector, sector);
        volatileStore(status, cast(ubyte) 0xff);
        descriptors[0] = Descriptor(cast(ulong) request, 16, 1, 1);
        if (type == RequestType.flush)
            descriptors[1] = Descriptor(cast(ulong) status, 1, 2, 0);
        else
        {
            descriptors[1] = Descriptor(cast(ulong) data, 512, cast(ushort)(type == RequestType.read ? 3 : 1), 2);
            descriptors[2] = Descriptor(cast(ulong) status, 1, 2, 0);
        }
        // Descriptor metadata is CPU-owned; the device only reads it. The
        // release fence below publishes it together with the request header.
        volatileStore(available + 2 + submitted % queueLength, cast(ushort) 0);
        // Publish descriptors before advancing the index observed by the device.
        atomicFence!(MemoryOrder.rel)();
        volatileStore(available + 1, ++submitted);
        atomicFence!(MemoryOrder.seq)();
        volatileStore(notify, cast(ushort) 0);

        ulong started = readCounter();
        ulong timeout = counterFrequency() * 10;
        while (readCounter() - started < timeout)
        {
            ushort index = volatileLoad(used + 1);
            atomicFence!(MemoryOrder.acq)();
            lastUsedIndex = index;
            if (index == consumed)
                continue;
            auto element = (cast(UsedElement*)(used + 2)) + consumed % queueLength;
            // DMA is outside D's memory model: an acquire fence orders accesses
            // but does not make ordinary cached/compiler-folded loads observable.
            UsedElement completion;
            completion.id = volatileLoad(&element.id);
            completion.length = volatileLoad(&element.length);
            lastDeviceLength = completion.length;
            lastDeviceStatus = volatileLoad(status);
            lastDeviceId = completion.id;
            if (cast(ushort)(index - consumed) != 1 || completion.id != 0
                    || completion.length != (type == RequestType.read ? 513 : 1) || lastDeviceStatus != 0)
            {
                failed = true;
                return Result.io;
            }
            ++consumed;
            return Result.ok;
        }
        failed = true;
        return Result.io;
    }

    Result read(ulong sector, ubyte[] output) @nogc nothrow
    {
        if (output.length != 512)
            return Result.invalid;
        auto result = transfer(sector, RequestType.read);
        if (result == Result.ok)
            foreach (index; 0 .. 512)
                output[index] = volatileLoad(data + index);
        return result;
    }

    Result write(ulong sector, const(ubyte)[] input) @nogc nothrow
    {
        if (input.length != 512)
            return Result.invalid;
        // A failed queue may still have an outstanding DMA request. Leave its
        // buffers untouched until a future reset path establishes ownership.
        if (failed)
            return Result.io;
        foreach (index; 0 .. 512)
            volatileStore(data + index, input[index]);
        return transfer(sector, RequestType.write);
    }

    BlockDevice interface_() @nogc nothrow
    {
        return BlockDevice(cast(ulong)&this, capacity, &readCallback, &writeCallback, &flushCallback);
    }

    private static Result flushCallback(ulong context) @nogc nothrow
    {
        auto driver = cast(VirtioBlock*) context;
        return driver.flushSupported ? driver.transfer(0, RequestType.flush) : Result.unsupported;
    }

    private static Result readCallback(ulong context, ulong sector, ubyte[] output) @nogc nothrow
    {
        return (cast(VirtioBlock*) context).read(sector, output);
    }

    private static Result writeCallback(ulong context, ulong sector, const(ubyte)[] input) @nogc nothrow
    {
        return (cast(VirtioBlock*) context).write(sector, input);
    }
}
