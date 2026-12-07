module arch.loongarch64.machine;
import abi.bootinfo;
import abi.native;
import kernel.task.execution;
import kernel.task.image : bootstrapStackTop, loadUserImage;
import kernel.task.backing : ContextFrames;
import arch.platform : finishOnKernelStack;
import arch.target : userBase = bootstrapUserBase;
import kernel.task.idle : waitForRunnable;
import kernel.task.services : systemServices;
import kernel.memory.virtual_ : MapFlags;
import arch.loongarch64.memory : encodeUserPage, updateUserPage;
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
}
struct Frame
{
    ulong[32] x;
    ulong pc, status;
}

struct UserTask
{
    ulong root;
    Frame* frame;
    uint syscalls, ticks;
}

__gshared UserTask[Execution.taskLimit] tasks;
__gshared uint current, preemptions;
__gshared bool isolationPassed;
__gshared Execution execution;
private __gshared ulong kernelRoot;
// LoongArch PTEs use physical byte addresses. The dirty bit permits writes;
// PLV3 grants user access, MAT=1 selects coherent cached memory, NX is bit 62.
private enum ulong valid = 1;
private enum ulong dirty = 1UL << 1;
private enum ulong coherentMemory = 1UL << 4;
private enum ulong isolationProbe = 0x02000000UL;

@nogc nothrow:
private ulong page(ref PhysicalAllocator allocator, ref ContextFrames backing, ulong count = 1)
{
    ulong address;
    backing.allocate(allocator, count, ulong.max, address);
    return address;
}

private Result makeTask(ref PhysicalAllocator allocator, uint index)
{
    // Four levels: PGD (39), PUD (30), PMD (21), PTE (12).
    auto backing = &execution.backing[index];
    ulong root = page(allocator, *backing), pud = page(allocator, *backing);
    ulong pmd = page(allocator, *backing), leaf = page(allocator, *backing);
    ulong stack = page(allocator, *backing, 4);
    ulong kernelPmd = page(allocator, *backing), kernelLeaf = page(allocator, *backing);
    if (!root || !pud || !pmd || !leaf || !stack || !kernelPmd || !kernelLeaf)
        return Result.exhausted;
    ulong pgdIndex = (userBase >> 39) & 511;
    ulong pudIndex = (userBase >> 30) & 511;
    ulong pmdIndex = (userBase >> 21) & 511;
    (cast(ulong*) root)[pgdIndex] = pud;
    (cast(ulong*) pud)[pudIndex] = pmd;
    (cast(ulong*) pmd)[pmdIndex] = leaf;
    // Explicit supervisor page gives a hardware privilege fault in the isolation test.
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
    ulong entry;
    auto result = loadUserImage(allocator, *memory, &encodeUserPage, entry);
    if (result != Result.ok)
        return result;
    auto frame = cast(Frame*)(stack + 16384 - Frame.sizeof);
    *frame = Frame.init;
    frame.pc = entry;
    frame.status = 7;
    frame.x[3] = userBase + bootstrapStackTop;
    frame.x[23] = index + 1;
    tasks[index] = UserTask(root, frame, 0, 0);
    return Result.ok;
}

void runUsers(ref PhysicalAllocator allocator, BootInfo* info)
{
    if (execution.initialize(&systemServices, &makeTask) != Result.ok)
        panic("initial task policy");
    ContextFrames kernelBacking;
    kernelRoot = page(allocator, kernelBacking);
    if (!kernelRoot)
        panic("kernel page tables");
    execution.beginResourceAccounting(allocator);
    if (makeTask(allocator, 0) != Result.ok || makeTask(allocator, 1) != Result.ok)
        panic("bootstrap user task creation");
    la_timer((la_frequency() / 100) & ~3UL);
    line("PASS LoongArch page tables, PLV3 contexts and timer prepared");
    la_enter(tasks[0].root, tasks[0].frame);
}

private Frame* schedule(Frame* saved)
{
    execution.reapInactive(current);
    tasks[current].frame = saved;
    uint next = execution.next(current);
    if (next == uint.max)
        next = waitForRunnable(execution, current);
    if (next == uint.max)
    {
        finishOnKernelStack();
        panic("kernel finish returned");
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

extern (C) void kernel_users_finished()
{
    la_switch(kernelRoot);
    execution.reapInactive(uint.max);
    if (!isolationPassed || !preemptions || !tasks[0].syscalls || !tasks[1].syscalls || !tasks[0].ticks || !tasks[1].ticks)
        panic("LoongArch userspace tests incomplete");
    if (!execution.testsPassed())
        panic("capability IPC hardware tests incomplete");
    if (!execution.resourcesReclaimed())
        panic("user memory and file exit reclamation");
    line("PASS user anonymous memory and file handles reclaimed on exit");
    line("PASS user image and stack frames reclaimed on exit");
    line("PASS task page tables and kernel stacks reclaimed on exit");
    line("PASS capability-checked cross-address-space IPC call/reply and timeout");
    line("PASS PLV3 syscalls from both address spaces");
    write("PASS timer preemption switches=");
    hex(preemptions);
    write("\n");
    line("BOOT TEST PASS");
    arch_test_exit(0x10);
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
        if (execution.hasPeer(current))
            ++preemptions;
        return schedule(frame);
    }
    if ((cause >= 1 && cause <= 7))
    {
        uint access = cause == 3 || cause == 6 ? MapFlags.execute
            : cause == 2 || cause == 4 ? MapFlags.write : MapFlags.read;
        if (cause <= 3)
        {
            auto result = execution.handleUserFault(current, address, access);
            if (result == Result.ok)
                return frame;
            if (result == Result.wouldBlock)
                return schedule(frame);
        }
        if (cause == 7 && address == 0x02000000 && current == 0)
        {
            isolationPassed = true;
            line("PASS user write to supervisor page rejected by hardware");
        }
        else
            line("User task terminated: invalid memory access");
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
        execution.stopFault(current);
        return schedule(frame);
    }
    frame.pc += 4;
    ++tasks[current].syscalls;
    execution.invoke(current, frame.x[11], frame.x[4], frame.x[5], frame.x[6]);
    return schedule(frame);
}
