module tests.management;

import abi.native;
import kernel.capability.space;
import kernel.memory.physical;
import kernel.memory.space;
import kernel.memory.virtual_;
import kernel.smp.work;
import kernel.task.services;
import servers.device_manager.service;
import servers.vfs.service;
import servers.vfs.session;

alias Report = void function(const(char)[]) @nogc nothrow;
// Fixtures live outside the small per-CPU kernel stacks.
private __gshared PhysicalAllocator allocator;
private __gshared UserMemory memory;
private __gshared Vfs filesystem;
private __gshared KernelServices services;
private __gshared CapabilitySpace capabilities;
private __gshared DeviceManager devices;
private __gshared WorkPool pool;
align(4096) private __gshared ubyte[6 * 4096] frames;
private __gshared uint updates, removals;

private void update(ulong root, ulong leaf, ulong index, ulong physical, uint flags) @nogc nothrow
{
    ++updates;
    if (!physical)
        ++removals;
}

private Result job(uint cpu, ulong value, out ulong output) @nogc nothrow
{
    output = value * 17 + cpu;
    return Result.ok;
}

private Result invalidRead(ulong context, ulong offset, ubyte[] data, out size_t count) @nogc nothrow
{
    count = data.length + 1;
    return Result.ok;
}

uint managementContracts(Report report) @nogc nothrow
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

    allocator = PhysicalAllocator.init;
    check(allocator.add(cast(ulong) frames.ptr, frames.length) == Result.ok, "FAIL managed memory fixture");
    frames[] = 0xa5;
    updates = removals = 0;
    memory.initialize(&allocator, &update, 0, 0, 0x10000, ulong.max);
    ulong address, other;
    check(memory.reserve(2, 3, address) == Result.ok && address == 0x10000 && allocator.available == 6,
            "FAIL lazy reservation");
    check(memory.reserve(1, 7, other) == Result.denied && memory.reserve(1, 5, other) == Result.denied,
            "FAIL anonymous executable denial");
    check(memory.fault(address, MapFlags.write) == Result.ok && allocator.available == 5 && frames[0] == 0,
            "FAIL demand zero page");
    check(memory.fault(address, MapFlags.write) == Result.ok && allocator.available == 5,
            "FAIL duplicate demand fault");
    auto content = cast(const(ubyte)[]) "cross-page copy";
    ubyte[15] output;
    check(memory.copyOut(address + 4090, content) == Result.ok && allocator.available == 4,
            "FAIL cross-page copyout");
    check(memory.copyIn(address + 4090, output[]) == Result.ok && output[] == content,
            "FAIL cross-page copyin");
    check(memory.validate(ulong.max - 1, 4, 1) == Result.invalid, "FAIL checked copy overflow");
    check(memory.copyIn(address - 1, output[]) == Result.denied, "FAIL checked copy outside ownership");
    check(memory.protect(address, 1) == Result.ok && memory.copyOut(address, content) == Result.denied,
            "FAIL managed read-only protection");
    check(memory.protect(address, 5) == Result.denied && memory.protect(address + 4096, 3) == Result.notFound,
            "FAIL managed protection authority");
    check(memory.release(address) == Result.ok && allocator.available == 6 && removals == 2,
            "FAIL managed page release");
    check(memory.release(address) == Result.notFound && memory.copyIn(address, output[]) == Result.denied,
            "FAIL managed stale address");
    check(memory.reserve(1, 3, other) == Result.ok && other == address
            && memory.fault(other, 1) == Result.ok && frames[4090] == 0,
            "FAIL recycled frame zeroing");
    ulong image, stack;
    check(allocator.allocate(2, image) == Result.ok && allocator.allocate(1, stack) == Result.ok
            && memory.track(0x4000, image, 2, MapFlags.read | MapFlags.execute) == Result.ok
            && memory.track(0x8000, stack, 1, MapFlags.read | MapFlags.write) == Result.ok,
            "FAIL managed initial frame ownership");
    check(memory.track(0x9000, stack, 1, MapFlags.read) == Result.busy
            && memory.release(0x8000) == Result.notFound, "FAIL managed initial mapping protection");
    check(memory.clear() == Result.ok && allocator.available == 6 && removals == 6
            && memory.copyIn(0x4000, output[]) == Result.denied, "FAIL managed exit reclaim");
    report("PASS demand paging ownership protection and checked copy contracts");

    filesystem = Vfs.init;
    filesystem.initialize();
    services = KernelServices.init;
    services.filesystem = &filesystem;
    check(filesystem.mountMemory("/tmp") == Result.ok, "FAIL RAM mount");
    check(filesystem.create("/tmp/file", NodeKind.file) == Result.ok, "FAIL mounted RAM create");
    ulong handle, replacement;
    size_t count;
    check(services.files.open(filesystem, 1, "/tmp/file", 3, handle) == Result.ok, "FAIL file open");
    check(services.files.write(filesystem, 2, handle, content, count) == Result.denied,
            "FAIL file owner authority");
    check(services.files.write(filesystem, 1, handle, content, count) == Result.ok && count == content.length,
            "FAIL file write offset");
    check(services.files.remove(filesystem, "/tmp/file") == Result.busy
            && filesystem.unmount("/tmp") == Result.busy, "FAIL live file mount freeze");
    check(services.files.seek(1, handle, 0) == Result.ok
            && services.files.read(filesystem, 1, handle, output[], count) == Result.ok && output[] == content,
            "FAIL file seek read");
    check(services.files.close(filesystem, 1, handle) == Result.ok
            && services.files.close(filesystem, 1, handle) == Result.stale, "FAIL file stale close");
    check(services.files.open(filesystem, 1, "/tmp/file", 1, replacement) == Result.ok && handle != replacement,
            "FAIL file handle generation");
    check(services.files.write(filesystem, 1, replacement, content, count) == Result.denied,
            "FAIL read-only file handle");

    // A denied destination must not advance the open file's offset.
    check(memory.reserve(1, 3, address) == Result.ok, "FAIL service memory reserve");
    check(services.invoke(1, memory, capabilities, Syscall.fileRead, replacement, 0xdead, 4)
            == -cast(long) Result.denied, "FAIL service destination preflight");
    check(services.invoke(1, memory, capabilities, Syscall.fileRead, replacement, address, 4) == 4,
            "FAIL service checked read");
    check(memory.copyIn(address, output[0 .. 4]) == Result.ok && output[0 .. 4] == content[0 .. 4],
            "FAIL denied read preserves offset");
    check(services.invoke(1, memory, capabilities, Syscall.fileSize, replacement, 0, 0) == content.length
            && services.invoke(2, memory, capabilities, Syscall.fileSize, replacement, 0, 0) == -cast(long) Result.denied
            && services.invoke(1, memory, capabilities, Syscall.fileSize, handle, 0, 0) == -cast(long) Result.stale,
            "FAIL file size ownership");
    check(services.files.seekEnd(filesystem, 1, replacement, -1) == Result.ok
            && services.files.seekEnd(filesystem, 1, replacement, long.min) == Result.invalid
            && services.files.read(filesystem, 1, replacement, output[], count) == Result.ok
            && count == 1 && output[0] == content[$ - 1], "FAIL seek end and rejected displacement");
    UtsName identity;
    auto identityBytes = (cast(ubyte*) &identity)[0 .. UtsName.sizeof];
    check(services.invoke(1, memory, capabilities, Syscall.uname, address, UtsName.sizeof - 1, 0)
            == -cast(long) Result.invalid, "FAIL uname wire size");
    check(services.invoke(1, memory, capabilities, Syscall.uname, 1, UtsName.sizeof, 0)
            == -cast(long) Result.denied, "FAIL uname invalid pointer");
    check(services.invoke(1, memory, capabilities, Syscall.uname, address, UtsName.sizeof, 0) == 0
            && memory.copyIn(address, identityBytes) == Result.ok
            && identity.sysname[0 .. 8] == "L4-Core\0" && identity.machine[0] != 0
            && identity.machine[$ - 1] == 0, "FAIL uname checked identity copy");
    services.closeOwner(1);
    memory.clear();
    check(filesystem.openHandles == 0 && services.files.close(filesystem, 1, replacement) == Result.stale,
            "FAIL file exit cleanup");
    check(filesystem.mountMemory("/tmp/nested") == Result.ok && filesystem.unmount("/tmp") == Result.busy,
            "FAIL nested mount lifetime");
    check(filesystem.unmount("/tmp/nested") == Result.ok && filesystem.unmount("/tmp") == Result.ok
            && filesystem.find("/tmp/file") == -1, "FAIL mount reclamation");
    report("PASS file ownership offsets mount routing and exit cleanup contracts");

    pool = WorkPool.init;
    ulong ticket, value;
    Result result;
    check(pool.activate(1) == Result.ok && pool.activate(1) == Result.busy && pool.online() == 2,
            "FAIL worker activation");
    check(pool.submit(1, &job, 7, ticket) == Result.ok && pool.requestStop(1) == Result.busy,
            "FAIL busy worker stop");
    check(pool.collect(1, ticket, result, value) == Result.wouldBlock, "FAIL worker early collect");
    check(pool.poll(1) && pool.collect(1, ticket, result, value) == Result.ok
            && result == Result.ok && value == 120, "FAIL worker completion ordering");
    check(pool.collect(1, ticket, result, value) == Result.stale, "FAIL worker stale ticket");
    ulong cancelled, replacementJob;
    check(pool.submit(1, &job, 8, cancelled) == Result.ok
            && pool.cancel(1, ticket) == Result.stale && pool.cancel(1, cancelled) == Result.ok
            && pool.collect(1, cancelled, result, value) == Result.stale,
            "FAIL worker cancel queued ticket");
    check(pool.submit(1, &job, 9, replacementJob) == Result.ok && pool.poll(1)
            && pool.cancel(1, replacementJob) == Result.busy
            && pool.collect(1, replacementJob, result, value) == Result.ok && value == 154,
            "FAIL worker cancellation after completion");
    check(pool.requestStop(1) == Result.ok && !pool.poll(1) && pool.online() == 1,
            "FAIL worker stop acknowledgement");
    report("PASS SMP work submission completion and stop contracts");

    devices = DeviceManager.init;
    Resource[2] overlap = [Resource(ResourceKind.mmio, 4096, 4096), Resource(ResourceKind.mmio, 4097, 8)];
    check(devices.register_(2, overlap[], null, null, 0) == Result.busy,
            "FAIL internal device resource overlap");
    check(devices.register_(2, overlap[0 .. 1], &invalidRead, null, 0) == Result.ok
            && devices.bind(2, 1) == Result.ok && devices.unregister(2) == Result.busy,
            "FAIL running device unregister");
    check(devices.read(2, 1, 0, output[], count) == Result.io && count == 0
            && devices.devices[0].state == DriverState.failed, "FAIL driver invalid completion quarantine");
    check(devices.unregister(2) == Result.ok && devices.register_(3, overlap[0 .. 1], null, null, 0) == Result.ok,
            "FAIL device resource release");
    report("PASS device resource lifetime and driver completion validation contracts");
    return failures;
}
