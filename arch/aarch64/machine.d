module arch.aarch64.machine;
import abi.bootinfo;
import abi.native;
import kernel.task.execution;
import kernel.task.idle : waitForRunnable;
import kernel.task.services : systemServices;
import kernel.memory.virtual_ : MapFlags;
import arch.aarch64.memory : updateUserPage;
import kernel.memory.physical;
import kernel.memory.device;
import kernel.main : panic;
import drivers.uart.console;
import core.volatile : volatileLoad, volatileStore;

extern (C) @nogc nothrow
{
    void a64_vectors();
    void a64_enter(ulong root, Frame* frame);
    void a64_switch(ulong root);
    void a64_timer();
    ulong a64_level();
    void arch_test_exit(uint code);
    extern __gshared ubyte user_program_begin, user_program_end;
}
struct Frame
{
    ulong[31] x;
    ulong sp, pc, status;
}

struct UserTask
{
    ulong root;
    Frame* frame;
    bool alive;
    uint syscalls, ticks;
}

__gshared UserTask[2] tasks;
__gshared uint current, preemptions;
__gshared bool isolationPassed;
__gshared Execution execution;
// Stage-1 descriptors with 4 KiB granules. MAIR index 0 is normal WB RAM;
// index 1 is device nGnRnE. PXN and UXN independently control execute access.
private enum ulong blockDescriptor = 1;
private enum ulong tableOrPage = 3;
private enum ulong deviceMemory = 1UL << 2;
private enum ulong userAccessible = 1UL << 6;
private enum ulong readOnly = 1UL << 7;
private enum ulong innerShareable = 3UL << 8;
private enum ulong accessFlag = 1UL << 10;
private enum ulong privilegedExecuteNever = 1UL << 53;
private enum ulong userExecuteNever = 1UL << 54;
private enum ulong userPage = tableOrPage | userAccessible | innerShareable | accessFlag;

@nogc nothrow:
private ulong page(ref PhysicalAllocator allocator, ulong pages = 1)
{
    ulong address;
    if (allocator.allocate(pages, address) != Result.ok)
        panic("AArch64 page allocation");
    (cast(ubyte*) address)[0 .. cast(size_t)(pages * 4096)] = 0;
    return address;
}

private void makeTask(ref PhysicalAllocator allocator, uint index)
{
    ulong root = page(allocator), middle = page(allocator), leaf = page(allocator);
    (cast(ulong*) root)[0] = blockDescriptor | deviceMemory | accessFlag | privilegedExecuteNever | userExecuteNever; // Device nGnRnE, supervisor, PXN UXN.
    (cast(ulong*) root)[1] = 0x40000000UL | blockDescriptor | innerShareable | accessFlag | userExecuteNever; // Supervisor RAM block, EL0 execute never.
    (cast(ulong*) root)[4] = middle | tableOrPage;
    (cast(ulong*) middle)[0] = leaf | tableOrPage;
    // A 48-bit top level also covers virt's PCI high-MMIO aperture above
    // 512 GiB. Firmware may place modern VirtIO BARs in that aperture.
    ulong top = page(allocator);
    (cast(ulong*) top)[0] = root | tableOrPage;
    foreach (window; deviceWindows[0 .. deviceWindowCount])
        for (ulong address = window.base & ~0x3fffffffUL; address < window.base + window.bytes; address += 0x40000000)
        {
            ulong topIndex = address >> 39;
            if (topIndex >= 512)
                panic("PCI aperture exceeds AArch64 address width");
            auto topEntries = cast(ulong*) top;
            if (!topEntries[topIndex])
                topEntries[topIndex] = page(allocator) | tableOrPage;
            auto directory = cast(ulong*)(topEntries[topIndex] & 0x0000fffffffff000UL);
            ulong slot = (address >> 30) & 511;
            if ((directory[slot] & 3) == tableOrPage)
                panic("PCI MMIO overlaps user aperture");
            directory[slot] = address | blockDescriptor | deviceMemory | accessFlag
                | privilegedExecuteNever | userExecuteNever;
        }
    ulong code = page(allocator, 4), stack = page(allocator), kstack = page(allocator, 4) + 16384;
    auto length = cast(size_t)(&user_program_end - &user_program_begin);
    if (length > 16384)
        panic("user code size");
    (cast(ubyte*) code)[0 .. length] = (&user_program_begin)[0 .. length];
    foreach (pageIndex; 0 .. 4)
        (cast(ulong*) leaf)[pageIndex] = (code + pageIndex * 4096) | userPage | readOnly | privilegedExecuteNever; // EL0 RX, EL1 PXN.
    (cast(ulong*) leaf)[8] = stack | userPage | privilegedExecuteNever | userExecuteNever; // EL0 RW, PXN UXN.
    auto memory = &execution.memory[index];
    memory.initialize(&allocator, &updateUserPage, top, leaf, 0x100000000 + 0x10000, ulong.max);
    if (memory.track(0x100000000, code, 4, MapFlags.read | MapFlags.execute) != Result.ok
            || memory.track(0x100008000, stack, 1, MapFlags.read | MapFlags.write) != Result.ok)
        panic("initial user memory ownership");
    auto frame = cast(Frame*)(kstack - Frame.sizeof);
    *frame = Frame.init;
    frame.pc = 0x100000000;
    frame.sp = 0x100009000;
    frame.x[19] = index + 1;
    tasks[index] = UserTask(top, frame, true, 0, 0);
}

private void timer()
{
    auto distributor = cast(uint*) 0x08000000;
    auto cpu = cast(uint*) 0x08010000;
    volatileStore(cast(ubyte*) distributor + 0x400 + 30, cast(ubyte) 0x80);
    volatileStore(distributor + 0x100 / 4, 1U << 30);
    volatileStore(distributor, 1U);
    volatileStore(cpu + 4 / 4, 0xffU);
    volatileStore(cpu, 1U);
    a64_timer();
}

void runUsers(ref PhysicalAllocator allocator, BootInfo* info)
{
    if (execution.initialize(&systemServices) != Result.ok)
        panic("initial task policy");
    if (a64_level() != 4)
        panic("AArch64 expects firmware EL1");
    makeTask(allocator, 0);
    makeTask(allocator, 1);
    execution.beginResourceAccounting(allocator);
    timer();
    line("PASS AArch64 page tables, EL0 contexts and GICv2 timer prepared");
    a64_enter(tasks[0].root, tasks[0].frame);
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
            panic("AArch64 userspace tests incomplete");
        if (!execution.testsPassed())
            panic("capability IPC hardware tests incomplete");
        if (!execution.resourcesReclaimed())
            panic("user memory and file exit reclamation");
        line("PASS user anonymous memory and file handles reclaimed on exit");
        line("PASS capability-checked cross-address-space IPC call/reply and timeout");
        line("PASS EL0 syscalls from both address spaces");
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
        tasks[current].frame.x[0] = completion.result;
        tasks[current].frame.x[1] = completion.word;
        tasks[current].frame.x[2] = completion.replyToken;
    }
    a64_switch(tasks[current].root);
    return tasks[current].frame;
}

extern (C) Frame* a64_dispatch(Frame* frame, ulong irq, ulong esr, ulong address)
{
    if (irq)
    {
        auto cpu = cast(uint*) 0x08010000;
        uint acknowledged = volatileLoad(cpu + 0xc / 4);
        if ((acknowledged & 1023) == 1023)
            return frame;
        if ((acknowledged & 1023) != 30)
            panic("unexpected GIC interrupt");
        a64_timer();
        volatileStore(cpu + 0x10 / 4, acknowledged);
        ++tasks[current].ticks;
        execution.tick();
        if (tasks[current ^ 1].alive)
            ++preemptions;
        return schedule(frame);
    }
    ulong exceptionClass = esr >> 26;
    if (exceptionClass == 0x24 || exceptionClass == 0x20)
    {
        uint access = exceptionClass == 0x20 ? MapFlags.execute : esr & 64 ? MapFlags.write : MapFlags.read;
        // DFSC/IFSC 4..7 denote translation faults; permission faults must not
        // be reinterpreted as anonymous page allocation requests.
        if ((esr & 0x3c) == 4 && execution.memory[current].fault(address, access) == Result.ok)
            return frame;
        if (address == 0x48000000 && (esr & 64) && current == 0)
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
    if ((esr >> 26) != 0x15)
    {
        write("ESR=");
        hex(esr);
        write(" FAR=");
        hex(address);
        write("\n");
        line("PASS user CPU exception contained to its task");
        tasks[current].alive = false;
        execution.stopFault(current);
        return schedule(frame);
    }
    ++tasks[current].syscalls;
    execution.invoke(current, frame.x[8], frame.x[0], frame.x[1], frame.x[2]);
    tasks[current].alive = execution.alive(current);
    return schedule(frame);
}

extern (C) void a64_exception(ulong esr, ulong pc, ulong address)
{
    write("EL1 ESR=");
    hex(esr);
    write(" PC=");
    hex(pc);
    write(" FAR=");
    hex(address);
    write("\n");
    panic("EL1 exception");
}
