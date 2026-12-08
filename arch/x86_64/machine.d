module arch.x86_64.machine;
import abi.bootinfo;
import abi.native;
import kernel.task.execution;
import kernel.task.image : bootstrapStackTop, loadUserImage;
import kernel.task.backing : ContextFrames;
import kernel.task.dispatch : userDispatch, UserDispatch;
import arch.target : userBase = bootstrapUserBase, bootstrapRamCeiling;
import arch.x86_64.smp : cpuManager, logicalCpu, enableLocalApic,
    calibrateLocalTimer, startLocalTimer, ackLocalTimer, userKickVector;
import core.atomic : atomicStore;
import kernel.task.services : systemServices;
import kernel.memory.virtual_ : MapFlags;
import arch.x86_64.memory : encodeUserPage, updateUserPage;
import kernel.memory.physical;
import kernel.memory.direct : attachRamTables, buildDirectMap;
import kernel.memory.device;
import drivers.uart.console;
import kernel.main : panic, storage;

extern (C) @nogc nothrow
{
    void port_out(ushort port, ubyte value);
    ubyte port_in(ushort port);
    void load_cr3(ulong physical);
    bool x86_has_1g_pages();
    ulong read_cr3();
    ulong read_msr(uint msr);
    uint cpu_id();
    void load_tables(void* gdt, void* idt);
    void isr_timer();
    void isr_storage_irq();
    void isr_user_kick();
    void isr_syscall();
    extern __gshared ulong[32] exception_entries;
    void isr_fatal();
    void isr_spurious();
    void arch_test_exit(uint code);
}
private enum uint storageIrqVector = 0x51;
struct TablePointer
{
align(1):
    ushort limit;
    ulong address;
}

struct Gate
{
align(1):
    ushort low, selector;
    ubyte ist, flags;
    ushort middle;
    uint high, reserved;
}

struct Tss
{
align(1):
    uint reserved;
    ulong rsp0, rsp1, rsp2;
    ulong reserved2;
    ulong[7] ist;
    ulong reserved3;
    ushort reserved4, iomap;
}

struct Frame
{
    ulong r15, r14, r13, r12, r11, r10, r9, r8, rdi, rsi, rbp, rdx, rcx, rbx, rax;
    ulong rip, cs, rflags, rsp, ss;
}

static assert(Frame.sizeof == 160);
static assert(Tss.sizeof == 104);
__gshared Gate[256] idt;
private struct LocalCpu
{
    ulong[7] gdt;
    Tss tss;
    align(16) ubyte[16384] entryStack;
    align(16) ubyte[4096] faultStack;
}

private __gshared LocalCpu[UserDispatch.cpuLimit] localCpus;
private __gshared uint timerCount;
struct UserTask
{
    ulong cr3;
    Frame frame;
    uint syscalls, ticks;
}

__gshared UserTask[Execution.taskLimit] tasks;
__gshared uint preemptions;
__gshared bool isolationPassed;
__gshared Execution execution;
private __gshared ulong kernelRoot;
private __gshared ulong ramRoot;

// x86-64 page descriptors: bit 7 selects a 2 MiB PDE; NX requires EFER.NXE.
private enum ulong present = 1;
private enum ulong writable = 1UL << 1;
private enum ulong userAccessible = 1UL << 2;
private enum ulong largePage = 1UL << 7;
private enum ulong noExecute = 1UL << 63;
private enum ulong userTable = present | writable | userAccessible;

@nogc nothrow:
void gate(uint number, ulong entry, ubyte flags, ubyte ist = 0)
{
    idt[number] = Gate(cast(ushort) entry, 8, ist, flags, cast(ushort)(entry >> 16), cast(uint)(entry >> 32), 0);
}

private void loadLocalTables(uint cpu)
{
    auto local = &localCpus[cpu];
    auto gdt = local.gdt.ptr;
    gdt[1] = 0x00af9a000000ffffUL; // Kernel code 0x08.
    gdt[2] = 0x00cf92000000ffffUL; // Kernel data 0x10.
    gdt[3] = 0x00cff2000000ffffUL; // User data 0x1b.
    gdt[4] = 0x00affa000000ffffUL; // User code 0x23.
    ulong address = cast(ulong)&local.tss;
    gdt[5] = 103 | ((address & 0xffffff) << 16) | (0x89UL << 40) | (((address >> 24) & 0xff) << 56);
    gdt[6] = address >> 32;
    local.tss.iomap = 104;
    local.tss.rsp0 = cast(ulong)(local.entryStack.ptr + local.entryStack.length);
    local.tss.ist[0] = cast(ulong)(local.faultStack.ptr + local.faultStack.length);
    auto gdtr = TablePointer(55, cast(ulong) gdt);
    auto idtr = TablePointer(cast(ushort)(idt.sizeof - 1), cast(ulong) idt.ptr);
    load_tables(&gdtr, &idtr);
}

private void initializeIdt()
{
    foreach (i; 0 .. 256)
        gate(i, cast(ulong)&isr_fatal, 0x8e, 1);
    foreach (i; 0 .. 32)
        gate(i, exception_entries[i], i == 3 || i == 4 ? 0xee : 0x8e, i == 8 ? 1 : 0);
    gate(32, cast(ulong)&isr_timer, 0x8e);
    gate(storageIrqVector, cast(ulong)&isr_storage_irq, 0x8e);
    gate(128, cast(ulong)&isr_syscall, 0xee);
    gate(userKickVector, cast(ulong)&isr_user_kick, 0x8e);
    gate(255, cast(ulong)&isr_spurious, 0x8e);
}

private ulong page(ref PhysicalAllocator allocator, ref ContextFrames backing, ulong count = 1)
{
    ulong address;
    backing.allocate(allocator, count, bootstrapRamCeiling, address);
    return address;
}

private ulong makeAddressSpace(ref PhysicalAllocator allocator, ref ContextFrames backing, out ulong userPt)
{
    ulong root = page(allocator, backing), pdpt = page(allocator, backing), kernelPd = page(allocator, backing);
    ulong userPd = page(allocator, backing);
    userPt = page(allocator, backing);
    if (!root || !pdpt || !kernelPd || !userPd || !userPt)
        return 0;
    auto pml4 = cast(ulong*) root;
    pml4[0] = pdpt | userTable;
    (cast(ulong*) pdpt)[0] = kernelPd | present | writable;
    (cast(ulong*) pdpt)[userBase >> 30] = userPd | userTable;
    for (uint i; i < 512; ++i)
        (cast(ulong*) kernelPd)[i] = cast(ulong) i * 0x200000 | present | writable | largePage;
    (cast(ulong*) userPd)[0] = userPt | userTable;
    // Retain driver MMIO after replacing the firmware's identity map. PCI
    // apertures need supervisor, uncacheable and NX mappings, not user access.
    foreach (window; deviceWindows[0 .. deviceWindowCount])
        for (ulong address = window.base & ~0x1fffffUL; address < window.base + window.bytes; address += 0x200000)
        {
            ulong topIndex = address >> 39;
            if (topIndex >= 256)
                panic("PCI aperture exceeds bootstrap x86 address width");
            if (!(pml4[topIndex] & present))
            {
                auto table = page(allocator, backing);
                if (!table)
                    return 0;
                pml4[topIndex] = table | present | writable;
            }
            auto directory = cast(ulong*)(pml4[topIndex] & 0x000ffffffffff000UL);
            ulong upper = (address >> 30) & 511;
            if (!(directory[upper] & present))
            {
                auto table = page(allocator, backing);
                if (!table)
                    return 0;
                directory[upper] = table | present | writable;
            }
            auto entries = cast(ulong*)(directory[upper] & 0x000ffffffffff000UL);
            ulong slot = (address >> 21) & 511;
            if (entries[slot] & userAccessible)
                panic("PCI MMIO overlaps user aperture");
            entries[slot] = address | present | writable | largePage | noExecute | (1UL << 4) | (1UL << 3);
        }
    attachRamTables(root, ramRoot);
    return root;
}

private Result makeTask(ref PhysicalAllocator allocator, uint id)
{
    auto backing = &execution.backing[id];
    ulong userPt;
    auto root = makeAddressSpace(allocator, *backing, userPt);
    if (!root)
        return Result.exhausted;
    auto memory = &execution.memory[id];
    memory.initialize(&allocator, &updateUserPage, root, userPt, userBase + 0x10000, bootstrapRamCeiling);
    ulong entry;
    auto result = loadUserImage(allocator, *memory, &encodeUserPage, entry);
    if (result != Result.ok)
        return result;
    tasks[id] = UserTask.init;
    tasks[id].cr3 = root;
    tasks[id].frame.rip = entry;
    tasks[id].frame.rsp = userBase + bootstrapStackTop;
    tasks[id].frame.cs = 0x23;
    tasks[id].frame.ss = 0x1b;
    tasks[id].frame.rflags = 0x202;
    tasks[id].frame.r12 = id + 1;
    return Result.ok;
}

private void setStorageIrq(bool enable)
{
    storage.transport.setQueueInterrupt(enable);
}

private void serviceStorageIrq()
{
    if (storage.transport.hasQueueInterrupt())
        execution.deliverStorageIrq();
    ackLocalTimer();
}

void runUsers(ref PhysicalAllocator allocator, BootInfo* info)
{
    if (execution.initialize(&systemServices, &makeTask) != Result.ok)
        panic("initial task policy");
    if (cpuManager.cpus[0].hardwareId < 255
            && storage.transport.configureQueueInterrupt(cast(uint) cpuManager.cpus[0].hardwareId,
                storageIrqVector) == Result.ok)
    {
        if (execution.installStorageIrq(&setStorageIrq) != Result.ok)
            panic("storage IRQ capability");
        line("VirtIO block MSI-X queue routed to the BSP");
    }
    initializeIdt();
    loadLocalTables(0);
    if (buildDirectMap(allocator, info, ramRoot, x86_has_1g_pages()) != Result.ok)
        panic("build supervisor direct RAM map");
    ContextFrames kernelBacking;
    ulong unusedLeaf;
    kernelRoot = makeAddressSpace(allocator, kernelBacking, unusedLeaf);
    if (!kernelRoot)
        panic("kernel page tables");
    execution.beginResourceAccounting(allocator);
    if (makeTask(allocator, 0) != Result.ok || makeTask(allocator, 1) != Result.ok)
        panic("bootstrap user task creation");
    // Firmware may place its stack beyond our low identity map: switch directly to a private stack.
    line("PASS x86-64 two hardware address spaces prepared (RX code, RW NX stacks)");
    line("PASS x86-64 exceptions and syscall gate installed");
    port_out(0x21, 0xff);
    port_out(0xa1, 0xff);
    timerCount = calibrateLocalTimer();
    if (!timerCount)
        panic("local APIC timer calibration");
    startLocalTimer(timerCount);
    userDispatch.initialize(execution, cpuManager.count);
    activate(0, 0);
    atomicStore(userDispatch.ready, true);
    enter_task(tasks[0].cr3, &tasks[0].frame);
}

private Frame* activate(uint cpu, uint task)
{
    userDispatch.claim(execution, cpu, task);
    auto context = &tasks[task];
    Completion completion;
    if (execution.resume(task, completion))
    {
        context.frame.rax = completion.result;
        context.frame.rsi = completion.word;
        context.frame.rdx = completion.replyToken;
    }
    return &context.frame;
}

extern (C) void enter_task(ulong cr3, Frame* frame) @nogc nothrow;

private Frame* schedule(uint cpu, uint previous)
{
    uint next = userDispatch.select(execution, cpu, previous);
    auto frame = activate(cpu, next);
    load_cr3(tasks[next].cr3);
    return frame;
}

void runSecondaryUsers(uint cpu)
{
    loadLocalTables(cpu);
    enableLocalApic();
    startLocalTimer(timerCount);
    load_cr3(kernelRoot);
    userDispatch.lock.lock();
    uint next = cpu == 1 ? 1 : userDispatch.select(execution, cpu, UserDispatch.noTask);
    auto frame = activate(cpu, next);
    ulong root = tasks[next].cr3;
    userDispatch.lock.unlock();
    enter_task(root, frame);
    panic("secondary user entry returned");
}

private uint detach(uint cpu, Frame* frame)
{
    uint task = userDispatch.depart(execution, cpu);
    tasks[task].frame = *frame;
    return task;
}

extern (C) void kernel_users_finished()
{
    load_cr3(kernelRoot);
    execution.reapInactive(uint.max);
    if (!isolationPassed || !tasks[0].syscalls || !tasks[1].syscalls || !preemptions || !tasks[0].ticks || !tasks[1]
            .ticks)
        panic("userspace/preemption/isolation test incomplete");
    if (!execution.testsPassed())
        panic("capability IPC hardware tests incomplete");
    if (!execution.resourcesReclaimed())
        panic("user memory and file exit reclamation");
    line("PASS user anonymous memory and file handles reclaimed on exit");
    line("PASS user image and stack frames reclaimed on exit");
    line("PASS task page tables reclaimed on exit");
    userDispatch.report(cpuManager.count);
    line("PASS capability-checked cross-address-space IPC call/reply and timeout");
    line("PASS ring 3 syscalls from both address spaces");
    write("PASS timer preemption switches=");
    hex(preemptions);
    write("\n");
    line("BOOT TEST PASS");
    arch_test_exit(0x10);
}

extern (C) Frame* interrupt_dispatch(Frame* frame, uint vector)
{
    if ((frame.cs & 3) != 3)
    {
        if (vector == storageIrqVector)
        {
            userDispatch.lock.lock();
            serviceStorageIrq();
            userDispatch.lock.unlock();
        }
        else if (vector == 32 || vector == userKickVector)
            ackLocalTimer();
        else
            panic("unexpected kernel interrupt");
        return frame;
    }
    uint cpu = logicalCpu();
    load_cr3(kernelRoot);
    userDispatch.enterKernel(cpu, vector == userKickVector);
    userDispatch.lock.lock();
    scope (exit) userDispatch.lock.unlock();
    uint current = detach(cpu, frame);
    if (vector == storageIrqVector)
    {
        serviceStorageIrq();
        return schedule(cpu, current);
    }
    if (vector == userKickVector)
    {
        ackLocalTimer();
        return schedule(cpu, current);
    }
    if (vector == 32)
    {
        ackLocalTimer();
        ++tasks[current].ticks;
        if (execution.hasPeer(current))
            ++preemptions;
        return schedule(cpu, current);
    }
    if (execution.alive(current))
    {
        ++tasks[current].syscalls;
        execution.invoke(current, cpu, frame.rax, frame.rdi, frame.rsi, frame.rdx);
    }
    return schedule(cpu, current);
}

extern (C) Frame* exception_dispatch(ulong* saved, ulong address)
{
    ulong vector = saved[15], error = saved[16], cs = saved[18];
    if ((cs & 3) != 3 || vector == 2 || vector == 8 || vector == 18)
        panic("kernel CPU exception");
    // Discard vector/error while preserving GPRs and the hardware IRET frame.
    for (uint i = 15; i != 0; --i)
        saved[i + 1] = saved[i - 1];
    auto frame = cast(Frame*)(saved + 2);
    uint cpu = logicalCpu();
    load_cr3(kernelRoot);
    userDispatch.enterKernel(cpu);
    userDispatch.lock.lock();
    scope (exit) userDispatch.lock.unlock();
    uint current = detach(cpu, frame);
    if (!execution.alive(current))
        return schedule(cpu, current);
    if (vector == 14)
    {
        uint access = error & 16 ? MapFlags.execute : error & 2 ? MapFlags.write : MapFlags.read;
        if (!(error & 1))
        {
            auto result = execution.handleUserFault(current, address, access);
            if (result == Result.ok || result == Result.wouldBlock)
                return schedule(cpu, current);
        }
        if (address == 0x02000000 && (error & 7) == 7 && current == 0)
        {
            isolationPassed = true;
            line("PASS user write to supervisor page rejected by hardware");
        }
        else
            line("User task terminated: invalid memory access");
    }
    else
        line("PASS user CPU exception contained to its task");
    execution.stopFault(current);
    return schedule(cpu, current);
}

extern (C) void fatal_exception(ulong* frame)
{
    panic("unhandled CPU exception");
}
