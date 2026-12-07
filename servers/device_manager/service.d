module servers.device_manager.service;
import abi.native;

enum ResourceKind : ubyte
{
    mmio,
    port,
    irq,
    dma
}

struct Resource
{
    ResourceKind kind;
    ulong base, length;
}

alias IoRead = Result function(ulong context, ulong offset, ubyte[] output, out size_t count) @nogc nothrow;
alias IoWrite = Result function(ulong context, ulong offset, const(ubyte)[] input, out size_t count) @nogc nothrow;
alias IoFlush = Result function(ulong context) @nogc nothrow;
enum DriverState : ubyte
{
    absent,
    registered,
    running,
    failed,
    stopped
}

struct Device
{
    uint id;
    ulong owner;
    DriverState state;
    Resource[8] resources;
    uint resourceCount;
    IoRead read;
    IoWrite write;
    IoFlush flush;
    ulong context;
}

struct DeviceManager
{
    Device[32] devices;
    Result register_(uint id, scope const(Resource)[] resources, IoRead read, IoWrite write, ulong context,
            IoFlush flush = null) @nogc nothrow
    {
        if (!id || resources.length > 8)
            return Result.invalid;
        foreach (ref d; devices)
            if (d.id == id && d.state != DriverState.absent)
                return Result.busy;
        foreach (index, r; resources)
        {
            if (!r.length || r.base > ulong.max - r.length)
                return Result.invalid;
            // A malformed driver's own claims must not overlap either.
            foreach (other; resources[0 .. index])
                if (other.kind == r.kind && other.base < r.base + r.length
                        && r.base < other.base + other.length)
                    return Result.busy;
            foreach (ref d; devices)
                if (d.state != DriverState.absent)
                    foreach (other; d.resources[0 .. d.resourceCount])
                        if (other.kind == r.kind && other.base < r.base + r.length && r.base < other.base + other
                                .length)
                            return Result.busy;
        }
        foreach (ref d; devices)
            if (d.state == DriverState.absent)
            {
                d.id = id;
                d.state = DriverState.registered;
                foreach (j, r; resources)
                    d.resources[j] = r;
                d.resourceCount = cast(uint) resources.length;
                d.read = read;
                d.write = write;
                d.flush = flush;
                d.context = context;
                return Result.ok;
            }
        return Result.exhausted;
    }

    Result bind(uint id, ulong owner) @nogc nothrow
    {
        if (!owner)
            return Result.invalid;
        foreach (ref d; devices)
            if (d.id == id)
            {
                if (d.state != DriverState.registered && d.state != DriverState.stopped)
                    return Result.busy;
                d.owner = owner;
                d.state = DriverState.running;
                return Result.ok;
            }
        return Result.notFound;
    }

    Result stateOf(uint id, out DriverState state) @nogc nothrow
    {
        state = DriverState.absent;
        foreach (ref d; devices)
            if (d.id == id)
            {
                state = d.state;
                return Result.ok;
            }
        return Result.notFound;
    }

    Result ownerOf(uint id, out ulong owner) @nogc nothrow
    {
        owner = 0;
        foreach (ref d; devices)
            if (d.id == id)
            {
                owner = d.owner;
                return Result.ok;
            }
        return Result.notFound;
    }

    Result stop(uint id, ulong owner, bool failed = false) @nogc nothrow
    {
        foreach (ref d; devices)
            if (d.id == id)
            {
                if (d.owner != owner || !owner)
                    return Result.denied;
                d.state = failed ? DriverState.failed : DriverState.stopped;
                d.owner = 0;
                return Result.ok;
            }
        return Result.notFound;
    }

    Result unregister(uint id) @nogc nothrow
    {
        foreach (ref device; devices)
            if (device.id == id)
            {
                if (device.state == DriverState.running || device.owner)
                    return Result.busy;
                // The owner must quiesce DMA/IRQs before stopping a driver.
                // Resource claims remain reserved until this explicit removal.
                device = Device.init;
                return Result.ok;
            }
        return Result.notFound;
    }

    void stopOwner(ulong owner) @nogc nothrow
    {
        if (!owner)
            return;
        foreach (ref device; devices)
            if (device.owner == owner)
            {
                device.owner = 0;
                device.state = DriverState.stopped;
            }
    }

    Result write(uint id, ulong owner, ulong offset, const(ubyte)[] data, out size_t count) @nogc nothrow
    {
        count = 0;
        foreach (ref d; devices)
            if (d.id == id)
            {
                if (!owner || d.owner != owner || d.state != DriverState.running)
                    return Result.denied;
                auto result = d.write is null ? Result.unsupported : d.write(d.context, offset, data, count);
                if (count > data.length)
                {
                    count = 0;
                    stop(id, owner, true);
                    return Result.io;
                }
                return result;
            }
        return Result.notFound;
    }

    Result flush(uint id, ulong owner) @nogc nothrow
    {
        if (!id || !owner)
            return Result.invalid;
        foreach (ref device; devices)
            if (device.id == id)
            {
                if (device.owner != owner || device.state != DriverState.running)
                    return Result.denied;
                return device.flush is null ? Result.unsupported : device.flush(device.context);
            }
        return Result.notFound;
    }

    Result read(uint id, ulong owner, ulong offset, ubyte[] data, out size_t count) @nogc nothrow
    {
        count = 0;
        foreach (ref d; devices)
            if (d.id == id)
            {
                if (!owner || d.owner != owner || d.state != DriverState.running)
                    return Result.denied;
                auto result = d.read is null ? Result.unsupported : d.read(d.context, offset, data, count);
                if (count > data.length)
                {
                    count = 0;
                    stop(id, owner, true);
                    return Result.io;
                }
                return result;
            }
        return Result.notFound;
    }
}
