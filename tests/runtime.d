module tests.runtime;

import abi.native;
import drivers.block.device : BlockDevice;
import kernel.job.manager;
import kernel.sync : Mutex, SpinLock;
import kernel.task.model : Scheduler, ThreadState;
import kernel.task.process;
import servers.storage.partition;

alias Report = void function(const(char)[]) @nogc nothrow;

align(4096) private __gshared ubyte[4096] disk;

private Result diskRead(ulong context, ulong sector, ubyte[] output) @nogc nothrow
{
    if (context != cast(ulong) disk.ptr || sector >= 8 || output.length != 512)
        return Result.invalid;
    foreach (i; 0 .. 512)
        output[i] = disk[cast(size_t)(sector * 512) + i];
    return Result.ok;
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
    BlockDevice device = BlockDevice(cast(ulong) disk.ptr, 8, &diskRead, null);
    PartitionTable table;
    check(table.discover(device) == Result.ok && table.scheme == PartitionScheme.mbr
            && table.count == 1 && table.partitions[0].first == 2
            && table.partitions[0].sectors == 3,
            "FAIL MBR partition discovery");

    disk[] = 0;
    foreach (i, character; cast(const(ubyte)[]) "EFI PART")
        disk[512 + i] = character;
    disk[524] = 92;   // header size
    disk[584] = 2;    // entries LBA
    disk[592] = 2;    // entries count
    disk[596] = 128;  // entry size
    disk[1024] = 0x01; // non-empty partition type GUID
    disk[1056] = 3;   // first LBA
    disk[1064] = 4;   // last LBA
    check(table.discover(device) == Result.ok && table.scheme == PartitionScheme.gpt
            && table.count == 1 && table.partitions[0].first == 3
            && table.partitions[0].sectors == 2,
            "FAIL GPT partition discovery");
    report("PASS MBR/GPT partition geometry contracts");

    return failures;
}
