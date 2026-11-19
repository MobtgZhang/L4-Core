module arch.loongarch64.machine;
import abi.bootinfo;
import abi.native;
import kernel.task.execution;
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
    ulong root = page(allocator), middle = page(allocator), leaf = page(allocator);
    (cast(ulong*) root)[1] = middle;
    (cast(ulong*) middle)[0] = leaf;
    ulong code = page(allocator, 4), stack = page(allocator), kstack = page(allocator, 4) + 16384;
    auto bytes = cast(size_t)(&user_program_end - &user_program_begin);
    if (bytes > 16384)
        panic("LoongArch user image size");
    (cast(ubyte*) code)[0 .. bytes] = (&user_program_begin)[0 .. bytes];
    foreach (pageIndex; 0 .. 4)
        (cast(ulong*) leaf)[pageIndex] = (code + pageIndex * 4096) | userPage; // Valid, PLV3, coherent, read-only executable.
    (cast(ulong*) leaf)[8] = stack | userPage | dirty | noExecute; // Pages 4..7 are unmapped guards.
    // Explicit supervisor page gives a hardware privilege fault in the isolation test.
    ulong kernelMiddle = page(allocator), kernelLeaf = page(allocator);
    (cast(ulong*) root)[0] = kernelMiddle;
    (cast(ulong*) kernelMiddle)[16] = kernelLeaf;
    (cast(ulong*) kernelLeaf)[0] = 0x02000000UL | valid | dirty | coherentMemory;
    auto frame = cast(Frame*)(kstack - Frame.sizeof);
    *frame = Frame.init;
    frame.pc = 0x40000000;
    frame.status = 7;
    frame.x[3] = 0x40009000;
    frame.x[23] = index + 1;
    tasks[index] = UserTask(root, code, frame, true, 0, 0);
}

void runUsers(ref PhysicalAllocator allocator, BootInfo* info)
{
    if (execution.initialize() != Result.ok)
        panic("initial task policy");
    makeTask(allocator, 0);
    makeTask(allocator, 1);
    la_timer((la_frequency() / 100) & ~3UL);
    line("PASS LoongArch page tables, PLV3 contexts and timer prepared");
    la_enter(tasks[0].root, tasks[0].frame);
}

private Frame* schedule(Frame* saved)
{
    tasks[current].frame = saved;
    uint next = execution.next(current);
    if (next == uint.max)
    {
        if (tasks[0].alive || tasks[1].alive)
            panic("initial tasks deadlocked; idle thread is not installed");
        if (!isolationPassed || !preemptions || !tasks[0].syscalls || !tasks[1].syscalls || !tasks[0].ticks || !tasks[1]
                .ticks)
            panic("LoongArch userspace tests incomplete");
        if (!execution.testsPassed())
            panic("capability IPC hardware tests incomplete");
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
    if (cause == 7 && address == 0x02000000 && current == 0)
    {
        isolationPassed = true;
        tasks[current].alive = false;
        execution.stop(current);
        line("PASS user write to supervisor page rejected by hardware");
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
        panic("unexpected PLV3 exception");
    }
    frame.pc += 4;
    ++tasks[current].syscalls;
    if (Execution.handles(frame.x[11]))
    {
        execution.invoke(current, frame.x[11], frame.x[4], frame.x[5], frame.x[6]);
        return schedule(frame);
    }
    switch (frame.x[11])
    {
    case Syscall.yield_:
        frame.x[4] = 0;
        return schedule(frame);
    case Syscall.write:
        ulong addr = frame.x[4], bytes = frame.x[5];
        if (addr < 0x40000000 || bytes > 512 || addr - 0x40000000 > 16384 - bytes)
            frame.x[4] = cast(ulong)-cast(long) Result.denied;
        else
        {
            write("task ");
            hex(current + 1);
            write(": ");
            write((cast(const(char)*)(tasks[current].code + addr - 0x40000000))[0 .. cast(size_t) bytes]);
            frame.x[4] = bytes;
        }
        return frame;
    case Syscall.exit_:
        tasks[current].alive = false;
        execution.stop(current);
        return schedule(frame);
    case Syscall.abiVersion:
        frame.x[4] = nativeAbiVersion;
        return frame;
    default:
        frame.x[4] = cast(ulong)-cast(long) Result.unsupported;
        return frame;
    }
}
