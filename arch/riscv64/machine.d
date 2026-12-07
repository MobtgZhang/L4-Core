module arch.riscv64.machine;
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
import arch.riscv64.memory : encodeUserPage, updateUserPage;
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
    uint syscalls, ticks;
}

__gshared UserTask[Execution.taskLimit] tasks;
__gshared uint current, preemptions;
__gshared bool isolationPassed;
__gshared Execution execution;
private __gshared ulong kernelRoot;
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
private enum ulong sv48Mode = 9UL << 60;

@nogc nothrow:
private ulong page(ref PhysicalAllocator allocator, ref ContextFrames backing, ulong pages = 1)
{
    ulong address;
    backing.allocate(allocator, pages, 0xc0000000, address);
    return address;
}

private ulong pointerPte(ulong address)
{
    return ((address >> 12) << 10) | valid;
}

private ulong makeAddressSpace(ref PhysicalAllocator allocator, ref ContextFrames backing, out ulong leaf)
{
    ulong root = page(allocator, backing), pud = page(allocator, backing), pmd = page(allocator, backing);
    leaf = page(allocator, backing);
    if (!root || !pud || !pmd || !leaf)
        return 0;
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
            {
                auto table = page(allocator, backing);
                if (!table)
                    return 0;
                rootEntries[rootIndex] = pointerPte(table);
            }
            if (rootEntries[rootIndex] & (readable | writable | executable))
                continue; // Existing supervisor superpage covers this IO range.
            auto pudEntries = cast(ulong*)((rootEntries[rootIndex] >> 10) << 12);
            ulong pudIndex = (address >> 30) & 511;
            if (!pudEntries[pudIndex])
            {
                auto table = page(allocator, backing);
                if (!table)
                    return 0;
                pudEntries[pudIndex] = pointerPte(table);
            }
            if (pudEntries[pudIndex] & (readable | writable | executable))
                continue; // Existing 1 GiB supervisor superpage covers this IO range.
            auto pmdEntries = cast(ulong*)((pudEntries[pudIndex] >> 10) << 12);
            ulong pmdIndex = (address >> 21) & 511;
            if (!pmdEntries[pmdIndex])
            {
                auto table = page(allocator, backing);
                if (!table)
                    return 0;
                pmdEntries[pmdIndex] = pointerPte(table);
            }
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
    return sv48Mode | (root >> 12);
}

private Result makeTask(ref PhysicalAllocator allocator, uint index)
{
    auto backing = &execution.backing[index];
    ulong leaf;
    auto rootSatp = makeAddressSpace(allocator, *backing, leaf);
    auto stack = rootSatp ? page(allocator, *backing, 4) : 0;
    if (!stack)
        return Result.exhausted;
    auto memory = &execution.memory[index];
    memory.initialize(&allocator, &updateUserPage, rootSatp, leaf, userBase + 0x10000, 0xc0000000);
    ulong entry;
    auto result = loadUserImage(allocator, *memory, &encodeUserPage, entry);
    if (result != Result.ok)
        return result;
    auto frame = cast(Frame*)(stack + 16384 - Frame.sizeof);
    *frame = Frame.init;
    frame.pc = entry;
    frame.status = 0x20; // SPIE; checked copies use supervisor physical aliases with SUM clear.
    frame.x[2] = userBase + bootstrapStackTop;
    frame.x[8] = index + 1;
    tasks[index] = UserTask(rootSatp, frame, 0, 0);
    return Result.ok;
}

void runUsers(ref PhysicalAllocator allocator, BootInfo* info)
{
    if (execution.initialize(&systemServices, &makeTask) != Result.ok)
        panic("initial task policy");
    ContextFrames kernelBacking;
    ulong unusedLeaf;
    kernelRoot = makeAddressSpace(allocator, kernelBacking, unusedLeaf);
    if (!kernelRoot)
        panic("kernel page tables");
    execution.beginResourceAccounting(allocator);
    if (makeTask(allocator, 0) != Result.ok || makeTask(allocator, 1) != Result.ok)
        panic("bootstrap user task creation");
    riscv_install(cast(ulong)&riscv_trap);
    riscv_timer();
    line("PASS RISC-V Sv48 address spaces and U-mode trap vector prepared");
    riscv_enter(tasks[0].frame, tasks[0].satp);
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
        tasks[current].frame.x[10] = completion.result;
        tasks[current].frame.x[11] = completion.word;
        tasks[current].frame.x[12] = completion.replyToken;
    }
    riscv_satp(tasks[current].satp);
    return tasks[current].frame;
}

extern (C) void kernel_users_finished()
{
    riscv_satp(kernelRoot);
    execution.reapInactive(uint.max);
    if (!isolationPassed || !tasks[0].syscalls || !tasks[1].syscalls || !preemptions || !tasks[0].ticks || !tasks[1].ticks)
        panic("RISC-V userspace tests incomplete");
    if (!execution.testsPassed())
        panic("capability IPC hardware tests incomplete");
    if (!execution.resourcesReclaimed())
        panic("user memory and file exit reclamation");
    line("PASS user anonymous memory and file handles reclaimed on exit");
    line("PASS user image and stack frames reclaimed on exit");
    line("PASS task page tables and kernel stacks reclaimed on exit");
    line("PASS capability-checked cross-address-space IPC call/reply and timeout");
    line("PASS U-mode syscalls from both address spaces");
    write("PASS timer preemption switches=");
    hex(preemptions);
    write("\n");
    line("BOOT TEST PASS");
    arch_test_exit(0x10);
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
        if (execution.hasPeer(current))
            ++preemptions;
        return schedule(frame);
    }
    if (cause == 12 || cause == 13 || cause == 15)
    {
        uint access = cause == 12 ? MapFlags.execute : cause == 15 ? MapFlags.write : MapFlags.read;
        auto result = execution.handleUserFault(current, address, access);
        if (result == Result.ok)
            return frame;
        if (result == Result.wouldBlock)
            return schedule(frame);
        if (cause == 15 && address == 0x88000000 && current == 0)
        {
            isolationPassed = true;
            line("PASS user write to supervisor page rejected by hardware");
        }
        else
            line("User task terminated: invalid memory access");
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
        execution.stopFault(current);
        return schedule(frame);
    }
    frame.pc += 4;
    ++tasks[current].syscalls;
    execution.invoke(current, frame.x[17], frame.x[10], frame.x[11], frame.x[12]);
    return schedule(frame);
}
