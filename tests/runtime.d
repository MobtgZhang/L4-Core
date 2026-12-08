module tests.runtime;

import abi.native;
import drivers.block.device : BlockDevice;
import kernel.job.manager;
import kernel.sync : Mutex, SpinLock;
import kernel.task.model : Scheduler, ThreadState;
import kernel.task.process;
import servers.storage.partition;
import servers.vfs.persistent : PersistentFiles, persistentMarker;

alias Report = void function(const(char)[]) @nogc nothrow;

align(4096) private __gshared ubyte[PersistentFiles.volumeSectors * 512] disk;

private Result diskRead(ulong context, ulong sector, ubyte[] output) @nogc nothrow
{
    if (context != cast(ulong) disk.ptr || sector >= disk.length / 512 || output.length != 512)
        return Result.invalid;
    foreach (i; 0 .. 512)
        output[i] = disk[cast(size_t)(sector * 512) + i];
    return Result.ok;
}

private Result diskWrite(ulong context, ulong sector, const(ubyte)[] input) @nogc nothrow
{
    if (context != cast(ulong) disk.ptr || sector >= disk.length / 512 || input.length != 512)
        return Result.invalid;
    foreach (index; 0 .. 512)
        disk[sector * 512 + index] = input[index];
    return Result.ok;
}

private Result diskFlush(ulong context) @nogc nothrow
{
    return context == cast(ulong) disk.ptr ? Result.ok : Result.invalid;
}

private void writeGptHeader(ulong location, ulong alternate, ulong entries, uint checksum) @nogc nothrow
{
    auto header = disk[location * 512 .. (location + 1) * 512];
    header[0 .. 8] = cast(const(ubyte)[]) "EFI PART";
    header[10] = 1;
    header[12] = 92;
    foreach (index; 0 .. 4)
        header[16 + index] = cast(ubyte)(checksum >> (index * 8));
    header[24] = cast(ubyte) location;
    header[32] = cast(ubyte) alternate;
    header[40] = 34;
    header[48] = 94;
    header[56] = 5;
    header[72] = cast(ubyte) entries;
    header[80] = 128;
    header[84] = 128;
    header[88] = 0x6f;
    header[89] = 0xa8;
    header[90] = 0xd9;
    header[91] = 0x0d;
}

uint runtimeContracts(Report report) @nogc nothrow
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

    Mutex mutex;
    ulong holder;
    check(mutex.tryLock(1) == Result.ok && mutex.holder(holder) == Result.ok && holder == 1,
            "FAIL mutex acquire");
    check(mutex.tryLock(2) == Result.busy, "FAIL mutex second owner");
    check(mutex.unlock(2) == Result.denied, "FAIL mutex foreign unlock");
    check(mutex.unlock(1) == Result.ok && mutex.holder(holder) == Result.busy,
            "FAIL mutex release");
    check(mutex.tryLock(2) == Result.ok && mutex.unlock(2) == Result.ok,
            "FAIL mutex reuse");

    SpinLock spin;
    check(spin.tryLock() == Result.ok && spin.held() && spin.tryLock() == Result.busy,
            "FAIL spin lock occupancy");
    spin.unlock();
    check(!spin.held() && spin.tryLock() == Result.ok, "FAIL spin lock release");
    spin.unlock();
    report("PASS spin lock and ownership-checked mutex contracts");

    Scheduler scheduler;
    ProcessManager processes;
    uint parent, child, invalidSlot;
    check(processes.create(0, 0x1000, 1, parent) == Result.ok
            && processes.create(parent, 0x2000, 2, child) == Result.ok,
            "FAIL process creation");
    check(processes.create(parent + 100, 0x3000, 3, invalidSlot) == Result.notFound,
            "FAIL process parent validation");
    uint duplicateSpace;
    check(processes.create(parent, 0x1000, 3, duplicateSpace) == Result.busy,
            "FAIL duplicate address-space ownership");
    check(processes.start(parent, scheduler) == Result.ok
            && processes.processes[parent].thread != 0
            && scheduler.threads[processes.processes[parent].thread].state == ThreadState.ready,
            "FAIL process thread start");
    check(processes.run(parent, scheduler) == Result.ok
            && processes.processes[parent].state == ProcessState.running,
            "FAIL process run");
    check(processes.suspend(parent, scheduler) == Result.ok
            && processes.processes[parent].state == ProcessState.suspended,
            "FAIL process suspend");
    check(processes.resume(parent, scheduler) == Result.ok
            && processes.processes[parent].state == ProcessState.ready,
            "FAIL process resume");
    uint stoppedThread = processes.processes[parent].thread;
    check(processes.stop(parent, scheduler, 7) == Result.ok
            && processes.processes[parent].thread == 0
            && scheduler.threads[stoppedThread].state == ThreadState.stopped,
            "FAIL process stop");
    int processCode;
    check(processes.wait(parent, processCode) == Result.ok && processCode == 7
            && !processes.alive(parent), "FAIL process wait and exit code");
    check(processes.reap(parent) == Result.ok && processes.processes[parent].state == ProcessState.vacant,
            "FAIL process reap");
    report("PASS bounded process lifecycle contracts");

    JobManager jobs;
    ulong first, second;
    check(jobs.submit(1, 7, 10, first) == Result.ok && jobs.submit(2, 8, 5, second) == Result.ok,
            "FAIL job submission");
    ulong invalidJob;
    check(jobs.submit(0, 9, 0, invalidJob) == Result.invalid, "FAIL job owner validation");
    check(jobs.assignOwned(2, first, 1) == Result.denied, "FAIL foreign job assignment");
    check(jobs.assignOwned(1, first, 1) == Result.ok && jobs.beginOwned(1, first) == Result.ok,
            "FAIL owner-checked job assignment");
    check(jobs.assignOwned(1, first, 1) == Result.busy, "FAIL job duplicate assignment");
    check(jobs.completeOwned(2, first, 119) == Result.denied, "FAIL foreign job completion");
    check(jobs.completeOwned(1, first, 119) == Result.ok && jobs.count(JobState.completed) == 1,
            "FAIL owner-checked job completion");
    JobState state;
    ulong resultValue;
    check(jobs.stateOf(first, state) == Result.ok && state == JobState.completed
            && jobs.resultOf(first, resultValue) == Result.ok && resultValue == 119,
            "FAIL job status introspection");
    check(jobs.cancelOwned(1, first) == Result.busy, "FAIL completed job cancellation");
    check(jobs.assignOwned(2, second, 2) == Result.ok && jobs.expire(10) == Result.ok
            && jobs.count(JobState.cancelled) == 1,
            "FAIL job deadline expiration");
    check(jobs.reapOwned(1, first) == Result.ok && jobs.reapOwner(2) == Result.ok
            && jobs.count(JobState.vacant) == 64,
            "FAIL owner-scoped job reclamation");
    report("PASS bounded job lifecycle contracts");

    disk[] = 0;
    disk[446] = 0x80; // boot indicator
    disk[450] = 0x83; // Linux partition type
    disk[454] = 2;    // first LBA
    disk[458] = 3;    // sector count
    disk[510] = 0x55;
    disk[511] = 0xaa;
    BlockDevice device = BlockDevice(cast(ulong) disk.ptr, 128, &diskRead, null);
    PartitionTable table;
    check(table.discover(device) == Result.ok && table.scheme == PartitionScheme.mbr
            && table.count == 1 && table.partitions[0].first == 2
            && table.partitions[0].sectors == 3,
            "FAIL MBR partition discovery");

    disk[] = 0;
    disk[450] = 0xee;
    disk[454] = 1;
    disk[458] = 127;
    disk[510] = 0x55;
    disk[511] = 0xaa;
    enum entry = 2 * 512 + 33 * 128;
    disk[entry] = 1;
    disk[entry + 16] = 3;
    disk[entry + 32] = 34;
    disk[entry + 40] = 36;
    foreach (offset; 0 .. 32 * 512)
        disk[95 * 512 + offset] = disk[2 * 512 + offset];
    writeGptHeader(1, 127, 2, 0x917f6fba);
    writeGptHeader(127, 1, 95, 0x4dce57be);
    check(table.discover(device) == Result.ok && table.scheme == PartitionScheme.gpt
            && table.count == 1 && table.partitions[0].first == 34
            && table.partitions[0].sectors == 3 && table.partitions[0].index == 33,
            "FAIL GPT partition discovery");
    disk[95 * 512] ^= 1;
    check(table.discover(device) == Result.invalid && table.count == 0
            && table.scheme == PartitionScheme.none, "FAIL GPT corrupt backup array accepted");
    disk[95 * 512] ^= 1;
    disk[512 + 16] ^= 1;
    check(table.discover(device) == Result.invalid, "FAIL GPT corrupt primary header accepted");
    disk[512 + 16] ^= 1;
    disk[entry + 72] ^= 1;
    check(table.discover(device) == Result.invalid, "FAIL GPT corrupt primary array accepted");
    disk[entry + 72] ^= 1;
    disk[450] = 0;
    check(table.discover(device) == Result.invalid, "FAIL GPT missing protective MBR accepted");
    report("PASS MBR/GPT partition geometry and checksum contracts");

    disk[] = 0;
    disk[0 .. persistentMarker.length] = cast(const(ubyte)[]) persistentMarker;
    device.sectors = disk.length / 512;
    device.writeSector = &diskWrite;
    device.flushSectors = &diskFlush;
    PersistentFiles volume;
    enum path = "/data/recovery";
    enum oldData = cast(const(ubyte)[]) "committed data";
    enum newData = cast(const(ubyte)[]) "replacement!!!";
    size_t count;
    ubyte[32] output;
    check(volume.mount(device, 0, device.sectors) == Result.ok && volume.create(path) == Result.ok
            && volume.write(path, 0, oldData, count) == Result.ok && count == oldData.length
            && volume.write(path, 0, newData, count) == Result.ok && count == newData.length,
            "FAIL persistent create and replace");
    volume = PersistentFiles.init;
    ulong bytes;
    check(volume.mount(device, 0, device.sectors) == Result.ok
            && volume.read(path, 0, output[], count, &bytes) == Result.ok
            && bytes == newData.length && output[0 .. count] == newData, "FAIL persistent remount");
    disk[7 * 512] ^= 1;
    volume = PersistentFiles.init;
    check(volume.mount(device, 0, device.sectors) == Result.ok
            && volume.read(path, 0, output[], count, &bytes) == Result.ok
            && bytes == oldData.length && output[0 .. count] == oldData, "FAIL persistent older bank recovery");
    check(volume.remove(path) == Result.ok, "FAIL persistent remove");
    volume = PersistentFiles.init;
    check(volume.mount(device, 0, device.sectors) == Result.ok
            && volume.read(path, 0, output[], count) == Result.notFound, "FAIL persistent deletion remount");
    report("PASS persistent file update and damaged-bank recovery contracts");

    return failures;
}
