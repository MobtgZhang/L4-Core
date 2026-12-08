module tests.contracts;
import abi.native;
import abi.bootinfo;
import kernel.memory.physical;
import kernel.memory.virtual_;
import kernel.capability.space;
import kernel.task.model;
import kernel.ipc.endpoint;
import kernel.smp.manager;
import servers.vfs.service;
import servers.device_manager.service;
import drivers.virtio.queue;
import tests.ipc : ipcContracts;
import tests.management : managementContracts;
import tests.runtime : runtimeContracts;
import tests.fat16 : fat16Contracts;
import tests.video : videoContracts;

alias Report = void function(const(char)[]) @nogc nothrow;
__gshared PhysicalAllocator allocator;
__gshared CapabilitySpace caps;
private __gshared CapabilitySpace recipientCaps;
__gshared Scheduler scheduler;
__gshared Vfs fs;
__gshared SmpManager smp;
__gshared DeviceManager devices;
align(4096) __gshared ubyte[8192] queueMemory;

private Result mockWrite(ulong context, ulong offset, const(ubyte)[] data, out size_t count) @nogc nothrow
{
    count = data.length;
    return context == 7 && offset == 0 ? Result.ok : Result.invalid;
}

private Result mockStart(ulong id, ulong entry, ulong context) @nogc nothrow
{
    return id == 4 && entry == 0x1000 && context == 1 ? Result.ok : Result.invalid;
}

uint contracts(Report report) @nogc nothrow
{
    uint failures, checks;
    void check(bool condition, const(char)[] name) @nogc nothrow
    {
        ++checks;
        if (!condition)
        {
            ++failures;
            report(name);
        }
    }

    allocator = PhysicalAllocator.init;
    check(allocator.add(0x100000, 0x400000) == Result.ok, "FAIL pmm add");
    check(allocator.add(0x110000, 0x1000) == Result.invalid, "FAIL pmm overlap");
    ulong a, b;
    check(allocator.allocate(2, a, 0x10000) == Result.ok && !(a & 65535), "FAIL pmm alignment");
    check(allocator.allocate(4, b) == Result.ok && b >= a + 8192, "FAIL pmm disjoint");
    check(allocator.release(a, 1) == Result.stale, "FAIL pmm partial free");
    check(allocator.release(a, 2) == Result.ok, "FAIL pmm release");
    check(allocator.release(a, 2) == Result.stale, "FAIL pmm double free");
    check(allocator.release(b, 4) == Result.ok && allocator.available == 1024 && allocator.count == 1, "FAIL pmm coalesce");
    check(allocator.allocate(0, a) == Result.invalid, "FAIL pmm zero");
    check(allocator.allocate(1, a, 4096, 0x80000) == Result.exhausted, "FAIL pmm ceiling");
    check(allocator.allocate(2, a, 0x10000, 0x123000, 0x111000) == Result.ok && a == 0x120000,
        "FAIL pmm aligned allocation above floor");
    check(allocator.allocate(2, b, 4096, 0x123000, 0x122000) == Result.exhausted,
        "FAIL pmm allocation crosses ceiling from floor");
    check(allocator.release(a, 2) == Result.ok, "FAIL pmm release above floor");
    check(allocator.add(ulong.max - 100, 4096) == Result.invalid, "FAIL pmm overflow");
    // Deterministic fragmentation and restoration exercises bookkeeping under reuse.
    ulong[64] frames;
    foreach (ref frame; frames)
        check(allocator.allocate(1, frame) == Result.ok, "FAIL pmm stress alloc");
    for (uint i; i < frames.length; i += 2)
        check(allocator.release(frames[i], 1) == Result.ok, "FAIL pmm stress even");
    for (uint i = 1; i < frames.length; i += 2)
        check(allocator.release(frames[i], 1) == Result.ok, "FAIL pmm stress odd");
    check(allocator.available == 1024 && allocator.count == 1, "FAIL pmm stress restore");
    report("PASS physical memory contracts");

    MemoryRegion[1] map = [MemoryRegion(0x100000, 0x4000, MemoryKind.loaderData, 0, 0)];
    BootInfo info;
    info.magic = bootMagic;
    info.version_ = bootVersion;
    info.size = BootInfo.sizeof;
    info.arch = architecture;
    info.memoryMap = cast(ulong) map.ptr;
    info.memoryCount = map.length;
    info.memoryStride = MemoryRegion.sizeof;
    info.initrdBase = 0x101000;
    info.initrdSize = 4097;
    info.reservedBase = 0x103000;
    info.reservedSize = 4096;
    check(initrdAllocationBytes(&info) == 8192, "FAIL initrd page range validation");
    info.initrdSize = 8193;
    check(!initrdAllocationBytes(&info), "FAIL initrd overlaps handoff arena");
    info.initrdSize = 4097;
    map[0].kind = MemoryKind.conventional;
    check(!initrdAllocationBytes(&info), "FAIL initrd requires loader-owned range");

    AddressSpace vm;
    check(vm.map(0x4000, 0x100000, 2, MapFlags.read | MapFlags.user) == Result.ok, "FAIL vm map");
    check(vm.map(0x5000, 0x200000, 1, MapFlags.read) == Result.busy, "FAIL vm overlap");
    check(vm.map(0x8000, 0x200000, 1, MapFlags.read | MapFlags.write | MapFlags.execute) == Result.denied, "FAIL vm WX");
    check(vm.translate(0x4123, MapFlags.read, a) == Result.ok && a == 0x100123, "FAIL vm translate");
    check(vm.translate(0x4123, MapFlags.write, a) == Result.denied, "FAIL vm permissions");
    check(vm.unmap(0x4000) == Result.ok && vm.translate(0x4000, 1, a) == Result.notFound, "FAIL vm unmap");
    report("PASS virtual memory policy contracts");

    caps = CapabilitySpace.init;
    ulong root, child, grandchild, replacement;
    CapabilitySpace.Slot* slot;
    check(caps.create(42, ObjectKind.frame, Rights.all, root) == Result.ok, "FAIL cap create");
    check(caps.derive(root, Rights.read | Rights.grant, child) == Result.ok, "FAIL cap derive");
    check(caps.derive(child, Rights.write, replacement) == Result.denied, "FAIL cap escalation");
    check(caps.derive(child, Rights.read, grandchild) == Result.ok, "FAIL cap grandchild");
    check(caps.revoke(root) == Result.ok, "FAIL cap revoke");
    check(caps.lookup(child, 0, slot) == Result.stale && caps.lookup(grandchild, 0, slot) == Result.stale, "FAIL cap recursive revoke");
    check(caps.create(43, ObjectKind.frame, Rights.read, replacement) == Result.ok && replacement != root, "FAIL cap generation");
    check(caps.lookup(root, 0, slot) == Result.stale, "FAIL cap stale reuse");
    check(caps.lookup(0x1000000ff, 0, slot) == Result.stale, "FAIL cap forged");
    ulong sibling, remote, remoteChild, reused;
    check(caps.create(44, ObjectKind.frame, Rights.all, root) == Result.ok
            && caps.derive(root, Rights.read, sibling) == Result.ok, "FAIL cap delegation root");
    check(caps.deriveTo(root, Rights.read | Rights.grant, recipientCaps, remote) == Result.ok
            && recipientCaps.derive(remote, Rights.read, remoteChild) == Result.ok,
        "FAIL cross-space derivation");
    check(recipientCaps.lookup(remote, Rights.write, slot) == Result.denied, "FAIL cross-space attenuation");
    recipientCaps.clear();
    check(recipientCaps.lookup(remote, 0, slot) == Result.stale
            && caps.lookup(sibling, Rights.read, slot) == Result.ok, "FAIL cap recipient cleanup");
    check(caps.deriveTo(root, Rights.read | Rights.grant, recipientCaps, reused) == Result.ok
            && reused != remote && recipientCaps.derive(reused, Rights.read, remoteChild) == Result.ok,
        "FAIL cap recipient reuse");
    check(caps.revoke(root) == Result.ok && recipientCaps.lookup(reused, 0, slot) == Result.stale
            && recipientCaps.lookup(remoteChild, 0, slot) == Result.stale
            && caps.lookup(sibling, 0, slot) == Result.stale, "FAIL cross-space revocation");
    report("PASS capability contracts");

    scheduler = Scheduler.init;
    uint one, two;
    check(scheduler.create(1, 8, one) == Result.ok && scheduler.create(2, 8, two) == Result.ok, "FAIL task create");
    auto first = scheduler.next();
    scheduler.yield_(first);
    check(scheduler.next() != first, "FAIL scheduler round robin");
    scheduler.yield_(two);
    Endpoint endpoint;
    Message message;
    message.length = 1;
    message.words[0] = 0xbeef;
    check(endpoint.send(scheduler, one, message, 10) == Result.wouldBlock, "FAIL ipc send blocking");
    check(endpoint.receive(scheduler, two) == Result.ok && scheduler.threads[two].message.words[0] == 0xbeef && scheduler
            .threads[one].state == ThreadState.ready, "FAIL ipc rendezvous");
    check(endpoint.send(scheduler, one, message, 10) == Result.wouldBlock, "FAIL ipc timeout setup");
    endpoint.expire(scheduler, 10);
    check(endpoint.count == 0 && scheduler.threads[one].message.label == cast(uint) Result.cancelled, "FAIL ipc timeout");
    message.length = 9;
    check(endpoint.send(scheduler, one, message) == Result.invalid, "FAIL ipc length");
    report("PASS task scheduler and IPC contracts");

    smp = SmpManager.init;
    check(smp.discover(0, true) == Result.ok && smp.discover(4) == Result.ok, "FAIL smp discover");
    check(smp.discover(4) == Result.busy, "FAIL smp duplicate");
    check(smp.start(1, 0x1000, 0x8000, null) == Result.unsupported && smp.online() == 1, "FAIL smp unsupported launch");
    check(smp.start(1, 0x1000, 0x8000, &mockStart) == Result.ok && smp.online() == 1, "FAIL smp not online before ack");
    check(smp.acknowledge(1) == Result.ok && smp.online() == 2, "FAIL smp acknowledge");
    check(smp.acknowledge(1) == Result.busy, "FAIL smp double ack");
    report("PASS SMP lifecycle contracts (mock launch)");

    fs = Vfs.init;
    fs.initialize();
    check(fs.create("/tmp", NodeKind.directory) == Result.ok, "FAIL vfs mkdir");
    check(fs.create("/tmp/file", NodeKind.file) == Result.ok, "FAIL vfs create");
    size_t size;
    check(fs.write("/tmp/file", 3, cast(const(ubyte)[]) "test", size) == Result.ok && size == 4, "FAIL vfs write");
    ubyte[16] data;
    check(fs.read("/tmp/file", 0, data[], size) == Result.ok && size == 7 && data[0] == 0 && data[3 .. 7] == cast(
            const(ubyte)[]) "test", "FAIL vfs read sparse");
    check(fs.write("/tmp/file", 2048, cast(const(ubyte)[]) "x", size) == Result.exhausted, "FAIL vfs overflow");
    check(fs.create("/tmp/../escape", NodeKind.file) == Result.invalid, "FAIL vfs traversal");
    check(fs.remove("/tmp") == Result.busy && fs.remove("/tmp/file") == Result.ok && fs.remove(
            "/tmp") == Result.ok, "FAIL vfs unlink");
    report("PASS filesystem contracts");

    devices = DeviceManager.init;
    Resource[1] resources = [Resource(ResourceKind.port, 0x3f8, 8)];
    check(devices.register_(1, resources[], null, &mockWrite, 7) == Result.ok, "FAIL device register");
    check(devices.register_(2, resources[], null, null, 0) == Result.busy, "FAIL device overlap");
    check(devices.bind(1, 1) == Result.ok, "FAIL driver bind");
    check(devices.write(1, 2, 0, cast(const(ubyte)[]) "a", size) == Result.denied, "FAIL io owner");
    check(devices.write(1, 1, 0, cast(const(ubyte)[]) "abc", size) == Result.ok && size == 3, "FAIL io write");
    check(devices.read(1, 1, 0, data[], size) == Result.unsupported, "FAIL io missing method");
    check(devices.stop(1, 1) == Result.ok && devices.write(1, 1, 0, data[], size) == Result.denied, "FAIL driver stop");
    report("PASS device driver and IO contracts");

    Virtqueue queue;
    check(queue.initialize(queueMemory.ptr, queueMemory.length, 8) == Result.ok, "FAIL virtqueue init");
    ushort id, done;
    uint bytes;
    check(queue.submit(0x100000, 512, true, id) == Result.ok, "FAIL virtqueue submit");
    check(queue.complete(done, bytes) == Result.wouldBlock, "FAIL virtqueue empty");
    auto used = cast(UsedElement*)(queue.used + 2);
    used[0] = UsedElement(id, 512);
    queue.used[1] = 1;
    check(queue.complete(done, bytes) == Result.ok && done == id && bytes == 512, "FAIL virtqueue complete");
    used[1] = UsedElement(999, 0);
    queue.used[1] = 2;
    check(queue.complete(done, bytes) == Result.io, "FAIL virtqueue malicious id");
    report("PASS virtqueue contracts (simulated DMA)");
    failures += managementContracts(report);
    failures += runtimeContracts(report);
    failures += ipcContracts(report);
    failures += fat16Contracts(report);
    failures += videoContracts(report);
    return failures;
}
