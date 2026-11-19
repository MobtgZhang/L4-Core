module arch.riscv64.machine;
import abi.bootinfo;
import abi.native;
import kernel.task.execution;
import kernel.memory.physical;
import kernel.main : panic;
import drivers.uart.console;

extern (C) @nogc nothrow
{
    void riscv_trap();
    void riscv_enter(Frame* frame, ulong satp);
    void riscv_install(ulong handler);
    void riscv_satp(ulong satp);
    void riscv_timer();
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
    ulong satp;
    Frame* frame;
    bool alive;
    uint syscalls, ticks;
}

__gshared UserTask[2] tasks;
__gshared uint current, preemptions;
__gshared bool isolationPassed;
__gshared Execution execution;
// Sv39 uses a PPN at bit 10. Non-leaf PTEs carry only V; leaf permissions
// include A/D because the bootstrap path does not emulate access/dirty faults.
private enum ulong valid = 1;
private enum ulong readable = 1UL << 1;
private enum ulong writable = 1UL << 2;
private enum ulong executable = 1UL << 3;
private enum ulong userAccessible = 1UL << 4;
private enum ulong accessed = 1UL << 6;
private enum ulong dirty = 1UL << 7;
private enum ulong supervisorData = valid | readable | writable | accessed | dirty;
private enum ulong userCode = valid | readable | executable | userAccessible | accessed;
private enum ulong userStack = supervisorData | userAccessible;

@nogc nothrow:
private ulong page(ref PhysicalAllocator allocator, ulong pages = 1)
{
    ulong address;
    if (allocator.allocate(pages, address) != Result.ok)
        panic("Sv39 page allocation");
    (cast(ubyte*) address)[0 .. cast(size_t)(pages * 4096)] = 0;
    return address;
}

private ulong pointerPte(ulong address)
{
    return ((address >> 12) << 10) | valid;
}

private void makeTask(ref PhysicalAllocator allocator, uint index)
{
    ulong root = page(allocator), middle = page(allocator), leaf = page(allocator);
    (cast(ulong*) root)[0] = supervisorData; // 1 GiB supervisor identity map for UART and platform registers, NX.
    (cast(ulong*) root)[2] = ((0x80000000UL >> 12) << 10) | supervisorData | executable; // Kernel RAM, supervisor.
    (cast(ulong*) root)[1] = pointerPte(middle);
    (cast(ulong*) middle)[0] = pointerPte(leaf);
    ulong code = page(allocator, 4), stack = page(allocator), kstack = page(allocator, 4) + 16384;
    auto bytes = cast(size_t)(&user_program_end - &user_program_begin);
    if (bytes > 16384)
        panic("user code size");
    (cast(ubyte*) code)[0 .. bytes] = (&user_program_begin)[0 .. bytes];
    foreach (pageIndex; 0 .. 4)
        (cast(ulong*) leaf)[pageIndex] = (((code + pageIndex * 4096) >> 12) << 10) | userCode;
    (cast(ulong*) leaf)[8] = ((stack >> 12) << 10) | userStack; // Unmapped pages 4..7 separate the RX image and RW stack.
    auto frame = cast(Frame*)(kstack - Frame.sizeof);
    *frame = Frame.init;
    frame.pc = 0x40000000;
    frame.status = 0x20;
    frame.x[2] = 0x40009000;
    frame.x[8] = index + 1;
    tasks[index] = UserTask((8UL << 60) | (root >> 12), frame, true, 0, 0);
}

void runUsers(ref PhysicalAllocator allocator, BootInfo* info)
{
    if (execution.initialize() != Result.ok)
        panic("initial task policy");
    makeTask(allocator, 0);
    makeTask(allocator, 1);
    riscv_install(cast(ulong)&riscv_trap);
    riscv_timer();
    line("PASS RISC-V Sv39 address spaces and U-mode trap vector prepared");
    riscv_enter(tasks[0].frame, tasks[0].satp);
}

private Frame* schedule(Frame* saved)
{
    tasks[current].frame = saved;
    uint next = execution.next(current);
    if (next == uint.max)
    {
        if (tasks[0].alive || tasks[1].alive)
            panic("initial tasks deadlocked; idle thread is not installed");
        if (!isolationPassed || !tasks[0].syscalls || !tasks[1].syscalls || !preemptions || !tasks[0].ticks || !tasks[1]
                .ticks)
            panic("RISC-V userspace tests incomplete");
        if (!execution.testsPassed())
            panic("capability IPC hardware tests incomplete");
        line("PASS capability-checked cross-address-space IPC call/reply and timeout");
        line("PASS U-mode syscalls from both address spaces");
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
        tasks[current].frame.x[10] = completion.result;
        tasks[current].frame.x[11] = completion.word;
        tasks[current].frame.x[12] = completion.replyToken;
    }
    riscv_satp(tasks[current].satp);
    return tasks[current].frame;
}

extern (C) Frame* riscv_dispatch(Frame* frame, ulong cause, ulong address)
{
    if (frame.status & 0x100)
        panic("kernel supervisor exception");
    if (cause == (1UL << 63 | 5))
    {
        riscv_timer();
        ++tasks[current].ticks;
        execution.tick();
        if (tasks[current ^ 1].alive)
            ++preemptions;
        return schedule(frame);
    }
    if (cause == 15 && address == 0x88000000 && current == 0)
    {
        isolationPassed = true;
        tasks[current].alive = false;
        execution.stop(current);
        line("PASS user write to supervisor page rejected by hardware");
        return schedule(frame);
    }
    if (cause != 8)
    {
        write("cause=");
        hex(cause);
        write(" address=");
        hex(address);
        write("\n");
        panic("unexpected U-mode exception");
    }
    frame.pc += 4;
    ++tasks[current].syscalls;
    if (Execution.handles(frame.x[17]))
    {
        execution.invoke(current, frame.x[17], frame.x[10], frame.x[11], frame.x[12]);
        return schedule(frame);
    }
    switch (frame.x[17])
    {
    case Syscall.yield_:
        frame.x[10] = 0;
        return schedule(frame);
    case Syscall.write:
        ulong address_ = frame.x[10], bytes = frame.x[11];
        if (address_ < 0x40000000 || bytes > 512 || address_ - 0x40000000 > 16384 - bytes)
            frame.x[10] = cast(ulong)-cast(long) Result.denied;
        else
        {
            // Supervisor access to U pages requires SUM. Copy from the trusted physical alias instead.
            auto root = cast(ulong*)((tasks[current].satp & ((1UL << 44) - 1)) << 12);
            auto middle = cast(ulong*)((root[1] >> 10) << 12);
            auto leaf = cast(ulong*)((middle[0] >> 10) << 12);
            auto physical = ((leaf[0] >> 10) << 12) + address_ - 0x40000000;
            write("task ");
            hex(current + 1);
            write(": ");
            write((cast(const(char)*) physical)[0 .. cast(size_t) bytes]);
            frame.x[10] = bytes;
        }
        return frame;
    case Syscall.exit_:
        tasks[current].alive = false;
        execution.stop(current);
        return schedule(frame);
    case Syscall.abiVersion:
        frame.x[10] = nativeAbiVersion;
        return frame;
    default:
        frame.x[10] = cast(ulong)-cast(long) Result.unsupported;
        return frame;
    }
}
