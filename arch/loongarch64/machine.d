module arch.loongarch64.machine;
import abi.bootinfo;
import abi.native;
import kernel.task.execution;
import kernel.task.idle : waitForRunnable;
import kernel.task.services : systemServices;
import kernel.memory.virtual_ : MapFlags;
import arch.loongarch64.memory : updateUserPage;
import kernel.memory.physical;
import kernel.main : panic;
import drivers.uart.console;

extern (C) @nogc nothrow
{
    void la_enter(ulong root, Frame* frame);
    void la_switch(ulong root);
    void la_timer(ulong period);
    void la_ack_timer();
    ulong la_frequency();
    void arch_test_exit(uint code);
    extern __gshared ubyte user_program_begin, user_program_end;
}
struct Frame
{
    ulong[32] x;
    ulong pc, status;
}

struct UserTask
{
    ulong root, code;
    Frame* frame;
    bool alive;
    uint syscalls, ticks;
}

__gshared UserTask[2] tasks;
__gshared uint current, preemptions;
__gshared bool isolationPassed;
__gshared Execution execution;
// LoongArch PTEs use physical byte addresses. The dirty bit permits writes;
// PLV3 grants user access, MAT=1 selects coherent cached memory, NX is bit 62.
private enum ulong valid = 1;
private enum ulong dirty = 1UL << 1;
private enum ulong userPrivilege = 3UL << 2;
private enum ulong coherentMemory = 1UL << 4;
private enum ulong noExecute = 1UL << 62;
private enum ulong userPage = valid | userPrivilege | coherentMemory;
private enum ulong userBase = 0x40000000UL;
private enum ulong isolationProbe = 0x02000000UL;

@nogc nothrow:
private ulong page(ref PhysicalAllocator allocator, ulong count = 1)
{
    ulong address;
    if (allocator.allocate(count, address) != Result.ok)
        panic("LoongArch page allocation");
    (cast(ubyte*) address)[0 .. cast(size_t)(count * 4096)] = 0;
    return address;
}

private void makeTask(ref PhysicalAllocator allocator, uint index)
{
    // Four levels: PGD (39), PUD (30), PMD (21), PTE (12).
    ulong root = page(allocator), pud = page(allocator), pmd = page(allocator), leaf = page(allocator);
    ulong pgdIndex = (userBase >> 39) & 511;
    ulong pudIndex = (userBase >> 30) & 511;
    ulong pmdIndex = (userBase >> 21) & 511;
    (cast(ulong*) root)[pgdIndex] = pud;
    (cast(ulong*) pud)[pudIndex] = pmd;
    (cast(ulong*) pmd)[pmdIndex] = leaf;
    ulong code = page(allocator, 4), stack = page(allocator), kstack = page(allocator, 4) + 16384;
    auto bytes = cast(size_t)(&user_program_end - &user_program_begin);
    if (bytes > 16384)
        panic("LoongArch user image size");
    (cast(ubyte*) code)[0 .. bytes] = (&user_program_begin)[0 .. bytes];
    ulong codePteIndex = (userBase >> 12) & 511;
    foreach (pageIndex; 0 .. 4)
        (cast(ulong*) leaf)[codePteIndex + pageIndex] = (code + pageIndex * 4096) | userPage; // Valid, PLV3, coherent, read-only executable.
    ulong stackPteIndex = ((userBase + 0x8000) >> 12) & 511;
    (cast(ulong*) leaf)[stackPteIndex] = stack | userPage | dirty | noExecute; // Unmapped guard pages follow.
    // Explicit supervisor page gives a hardware privilege fault in the isolation test.
    ulong kernelPmd = page(allocator), kernelLeaf = page(allocator);
    ulong kernelPgdIndex = (isolationProbe >> 39) & 511;
    ulong kernelPudIndex = (isolationProbe >> 30) & 511;
    ulong kernelPmdIndex = (isolationProbe >> 21) & 511;
    ulong kernelPteIndex = (isolationProbe >> 12) & 511;
    (cast(ulong*) root)[kernelPgdIndex] = pud;
    (cast(ulong*) pud)[kernelPudIndex] = kernelPmd;
    (cast(ulong*) kernelPmd)[kernelPmdIndex] = kernelLeaf;
    (cast(ulong*) kernelLeaf)[kernelPteIndex] = isolationProbe | valid | dirty | coherentMemory;
    auto memory = &execution.memory[index];
    memory.initialize(&allocator, &updateUserPage, root, leaf, userBase + 0x10000, ulong.max);
    if (memory.track(userBase, code, 4, MapFlags.read | MapFlags.execute) != Result.ok
            || memory.track(userBase + 0x8000, stack, 1, MapFlags.read | MapFlags.write) != Result.ok)
        panic("initial user memory ownership");
    auto frame = cast(Frame*)(kstack - Frame.sizeof);
    *frame = Frame.init;
    frame.pc = userBase;
    frame.status = 7;
    frame.x[3] = userBase + 0x9000;
    frame.x[23] = index + 1;
    tasks[index] = UserTask(root, code, frame, true, 0, 0);
}

void runUsers(ref PhysicalAllocator allocator, BootInfo* info)
{
    if (execution.initialize(&systemServices) != Result.ok)
        panic("initial task policy");
    makeTask(allocator, 0);
    makeTask(allocator, 1);
    execution.beginResourceAccounting(allocator);
    la_timer((la_frequency() / 100) & ~3UL);
    line("PASS LoongArch page tables, PLV3 contexts and timer prepared");
    la_enter(tasks[0].root, tasks[0].frame);
}

private Frame* schedule(Frame* saved)
{
    tasks[current].frame = saved;
    uint next = execution.next(current);
    if (next == uint.max)
        next = waitForRunnable(execution, current);
    if (next == uint.max)
    {
        if (!isolationPassed || !preemptions || !tasks[0].syscalls || !tasks[1].syscalls || !tasks[0].ticks || !tasks[1]
                .ticks)
            panic("LoongArch userspace tests incomplete");
        if (!execution.testsPassed())
            panic("capability IPC hardware tests incomplete");
        if (!execution.resourcesReclaimed())
            panic("user memory and file exit reclamation");
        line("PASS user anonymous memory and file handles reclaimed on exit");
        line("PASS capability-checked cross-address-space IPC call/reply and timeout");
        line("PASS PLV3 syscalls from both address spaces");
        write("PASS timer preemption switches=");
        hex(preemptions);
        write("\n");
        line("BOOT TEST PASS");
        arch_test_exit(0x10);
    }
    current = next;
    Completion completion;
    if (execution.resume(current, completion))
    {
        tasks[current].frame.x[4] = completion.result;
        tasks[current].frame.x[5] = completion.word;
        tasks[current].frame.x[6] = completion.replyToken;
    }
    la_switch(tasks[current].root);
    return tasks[current].frame;
}

extern (C) Frame* la_dispatch(Frame* frame, ulong status, ulong address)
{
    if ((frame.status & 3) != 3)
        panic("LoongArch kernel exception");
    uint cause = cast(uint)((status >> 16) & 63);
    if (cause == 0 && (status & (1UL << 11)))
    {
        la_ack_timer();
        ++tasks[current].ticks;
        execution.tick();
        if (tasks[current ^ 1].alive)
            ++preemptions;
        return schedule(frame);
    }
    if ((cause >= 1 && cause <= 7))
    {
        uint access = cause == 3 || cause == 6 ? MapFlags.execute
            : cause == 2 || cause == 4 ? MapFlags.write : MapFlags.read;
        if ((cause == 1 || cause == 2 || cause == 3)
                && execution.memory[current].fault(address, access) == Result.ok)
            return frame;
        if (cause == 7 && address == 0x02000000 && current == 0)
        {
            isolationPassed = true;
            line("PASS user write to supervisor page rejected by hardware");
        }
        else
            line("User task terminated: invalid memory access");
        tasks[current].alive = false;
        execution.stopFault(current);
        return schedule(frame);
    }
    if (cause != 11)
    {
        write("LoongArch cause=");
        hex(cause);
        write(" PC=");
        hex(frame.pc);
        write(" BADV=");
        hex(address);
        write("\n");
        line("PASS user CPU exception contained to its task");
        tasks[current].alive = false;
        execution.stopFault(current);
        return schedule(frame);
    }
    frame.pc += 4;
    ++tasks[current].syscalls;
    execution.invoke(current, frame.x[11], frame.x[4], frame.x[5], frame.x[6]);
    tasks[current].alive = execution.alive(current);
    return schedule(frame);
}
