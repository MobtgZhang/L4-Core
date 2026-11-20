module arch.riscv64.machine;
import abi.bootinfo;
import abi.native;
import kernel.task.execution;
import kernel.task.idle : waitForRunnable;
import kernel.task.services : systemServices;
import kernel.memory.virtual_ : MapFlags;
import arch.riscv64.memory : updateUserPage;
import kernel.memory.physical;
import kernel.memory.device;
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
// Sv48 uses four levels: PGD (47:39), PUD (38:30), PMD (29:21), PTE (20:12).
// Non-leaf PTEs carry only V; leaf permissions include A/D because the
// bootstrap path does not emulate access/dirty faults.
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
private enum ulong sv48Mode = 9UL << 60;
private enum ulong userBase = 0x100000000UL;

@nogc nothrow:
private ulong page(ref PhysicalAllocator allocator, ulong pages = 1)
{
    ulong address;
    if (allocator.allocate(pages, address) != Result.ok)
        panic("Sv48 page allocation");
    (cast(ubyte*) address)[0 .. cast(size_t)(pages * 4096)] = 0;
    return address;
}

private ulong pointerPte(ulong address)
{
    return ((address >> 12) << 10) | valid;
}

private void makeTask(ref PhysicalAllocator allocator, uint index)
{
    ulong root = page(allocator), pud = page(allocator), pmd = page(allocator), leaf = page(allocator);
    (cast(ulong*) root)[0] = pointerPte(pud);
    (cast(ulong*) pud)[0] = supervisorData; // 0..1 GiB supervisor identity for UART and platform registers.
    (cast(ulong*) pud)[2] = ((0x80000000UL >> 12) << 10) | supervisorData | executable; // Kernel RAM at 2 GiB.
    (cast(ulong*) pud)[4] = pointerPte(pmd); // User aperture begins at 4 GiB, beyond the PCI MMIO window.
    (cast(ulong*) pmd)[0] = pointerPte(leaf);
    foreach (window; deviceWindows[0 .. deviceWindowCount])
    {
        // Map the actual MMIO pages, not just a 2 MiB-aligned chunk start.
        ulong first = window.base & ~4095UL;
        for (ulong address = first; address < window.base + window.bytes; address += 4096)
        {
            ulong rootIndex = address >> 39;
            if (rootIndex >= 512)
                panic("PCI aperture exceeds Sv48 address width");
            auto rootEntries = cast(ulong*) root;
            if (!rootEntries[rootIndex])
                rootEntries[rootIndex] = pointerPte(page(allocator));
            if (rootEntries[rootIndex] & (readable | writable | executable))
                continue; // Existing supervisor superpage covers this IO range.
            auto pudEntries = cast(ulong*)((rootEntries[rootIndex] >> 10) << 12);
            ulong pudIndex = (address >> 30) & 511;
            if (!pudEntries[pudIndex])
                pudEntries[pudIndex] = pointerPte(page(allocator));
            if (pudEntries[pudIndex] & (readable | writable | executable))
                continue; // Existing 1 GiB supervisor superpage covers this IO range.
            auto pmdEntries = cast(ulong*)((pudEntries[pudIndex] >> 10) << 12);
            ulong pmdIndex = (address >> 21) & 511;
            if (!pmdEntries[pmdIndex])
                pmdEntries[pmdIndex] = pointerPte(page(allocator));
            if (pmdEntries[pmdIndex] & (readable | writable | executable))
                continue; // Existing 2 MiB supervisor superpage covers this IO range.
            auto leafEntries = cast(ulong*)((pmdEntries[pmdIndex] >> 10) << 12);
            ulong leafIndex = (address >> 12) & 511;
            if (leafEntries[leafIndex] & userAccessible)
                panic("PCI MMIO overlaps user aperture");
            if (leafEntries[leafIndex])
                continue; // Already mapped as supervisor IO by another capability window.
            leafEntries[leafIndex] = ((address >> 12) << 10) | supervisorData;
        }
    }
    ulong code = page(allocator, 4), stack = page(allocator), kstack = page(allocator, 4) + 16384;
    auto bytes = cast(size_t)(&user_program_end - &user_program_begin);
    if (bytes > 16384)
        panic("user code size");
    (cast(ubyte*) code)[0 .. bytes] = (&user_program_begin)[0 .. bytes];
    foreach (pageIndex; 0 .. 4)
        (cast(ulong*) leaf)[pageIndex] = (((code + pageIndex * 4096) >> 12) << 10) | userCode;
    (cast(ulong*) leaf)[8] = ((stack >> 12) << 10) | userStack; // Unmapped pages 4..7 separate the RX image and RW stack.
    ulong rootSatp = sv48Mode | (root >> 12);
    auto memory = &execution.memory[index];
    memory.initialize(&allocator, &updateUserPage, rootSatp, leaf, userBase + 0x10000, ulong.max);
    if (memory.track(userBase, code, 4, MapFlags.read | MapFlags.execute) != Result.ok
            || memory.track(userBase + 0x8000, stack, 1, MapFlags.read | MapFlags.write) != Result.ok)
        panic("initial user memory ownership");
    auto frame = cast(Frame*)(kstack - Frame.sizeof);
    *frame = Frame.init;
    frame.pc = userBase;
    frame.status = 0x20 | 0x40000; // SPIE plus SUM for supervisor user-buffer access.
    frame.x[2] = userBase + 0x9000;
    frame.x[8] = index + 1;
    tasks[index] = UserTask(rootSatp, frame, true, 0, 0);
}

void runUsers(ref PhysicalAllocator allocator, BootInfo* info)
{
    if (execution.initialize(&systemServices) != Result.ok)
        panic("initial task policy");
    makeTask(allocator, 0);
    makeTask(allocator, 1);
    execution.beginResourceAccounting(allocator);
    riscv_install(cast(ulong)&riscv_trap);
    riscv_timer();
    line("PASS RISC-V Sv48 address spaces and U-mode trap vector prepared");
    riscv_enter(tasks[0].frame, tasks[0].satp);
}

private Frame* schedule(Frame* saved)
{
    tasks[current].frame = saved;
    uint next = execution.next(current);
    if (next == uint.max)
        next = waitForRunnable(execution, current);
    if (next == uint.max)
    {
        if (!isolationPassed || !tasks[0].syscalls || !tasks[1].syscalls || !preemptions || !tasks[0].ticks || !tasks[1]
                .ticks)
            panic("RISC-V userspace tests incomplete");
        if (!execution.testsPassed())
            panic("capability IPC hardware tests incomplete");
        if (!execution.resourcesReclaimed())
            panic("user memory and file exit reclamation");
        line("PASS user anonymous memory and file handles reclaimed on exit");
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
    {
        write("supervisor exception cause=");
        hex(cause);
        write(" address=");
        hex(address);
        write(" pc=");
        hex(frame.pc);
        write("\n");
        panic("kernel supervisor exception");
    }
    if (cause == (1UL << 63 | 5))
    {
        riscv_timer();
        ++tasks[current].ticks;
        execution.tick();
        if (tasks[current ^ 1].alive)
            ++preemptions;
        return schedule(frame);
    }
    if (cause == 12 || cause == 13 || cause == 15)
    {
        uint access = cause == 12 ? MapFlags.execute : cause == 15 ? MapFlags.write : MapFlags.read;
        if (execution.memory[current].fault(address, access) == Result.ok)
            return frame;
        if (cause == 15 && address == 0x88000000 && current == 0)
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
    if (cause != 8)
    {
        write("cause=");
        hex(cause);
        write(" address=");
        hex(address);
        write("\n");
        if (cause & (1UL << 63))
            panic("unexpected supervisor interrupt");
        line("PASS user CPU exception contained to its task");
        tasks[current].alive = false;
        execution.stopFault(current);
        return schedule(frame);
    }
    frame.pc += 4;
    ++tasks[current].syscalls;
    execution.invoke(current, frame.x[17], frame.x[10], frame.x[11], frame.x[12]);
    tasks[current].alive = execution.alive(current);
    return schedule(frame);
}
