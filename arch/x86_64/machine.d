module arch.x86_64.machine;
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
import arch.x86_64.memory : encodeUserPage, updateUserPage;
import kernel.memory.physical;
import kernel.memory.device;
import drivers.uart.console;
import kernel.main : panic;

extern (C) @nogc nothrow
{
    void port_out(ushort port, ubyte value);
    ubyte port_in(ushort port);
    void load_cr3(ulong physical);
    ulong read_cr3();
    ulong read_msr(uint msr);
    uint cpu_id();
    void load_tables(void* gdt, void* idt);
    void context_enter(void* frame);
    void isr_timer();
    void isr_syscall();
    extern __gshared ulong[32] exception_entries;
    void isr_fatal();
    void arch_test_exit(uint code);
}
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
__gshared ulong[7] gdt;
__gshared Gate[256] idt;
__gshared Tss tss;
align(16) __gshared ubyte[16384] faultStack;
struct UserTask
{
    ulong cr3, stack;
    Frame* frame;
    uint syscalls, ticks;
}

__gshared UserTask[Execution.taskLimit] tasks;
__gshared uint current, preemptions, ticks;
__gshared bool isolationPassed;
__gshared Execution execution;
private __gshared ulong kernelRoot;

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

void tables()
{
    gdt[0] = 0;
    gdt[1] = 0x00af9a000000ffffUL; // Kernel code 0x08.
    gdt[2] = 0x00cf92000000ffffUL; // Kernel data 0x10.
    gdt[3] = 0x00cff2000000ffffUL; // User data 0x1b.
    gdt[4] = 0x00affa000000ffffUL; // User code 0x23.
    ulong address = cast(ulong)&tss;
    gdt[5] = 103 | ((address & 0xffffff) << 16) | (0x89UL << 40) | (((address >> 24) & 0xff) << 56);
    gdt[6] = address >> 32;
    tss.iomap = 104;
    tss.ist[0] = cast(ulong)(faultStack.ptr + faultStack.length);
    foreach (i; 0 .. 256)
        gate(i, cast(ulong)&isr_fatal, 0x8e, 1);
    foreach (i; 0 .. 32)
        gate(i, exception_entries[i], i == 3 || i == 4 ? 0xee : 0x8e, i == 8 ? 1 : 0);
    gate(32, cast(ulong)&isr_timer, 0x8e);
    gate(128, cast(ulong)&isr_syscall, 0xee);
    auto gdtr = TablePointer(55, cast(ulong) gdt.ptr);
    auto idtr = TablePointer(cast(ushort)(idt.sizeof - 1), cast(ulong) idt.ptr);
    load_tables(&gdtr, &idtr);
}

private ulong page(ref PhysicalAllocator allocator, ref ContextFrames backing, ulong count = 1)
{
    ulong address;
    backing.allocate(allocator, count, 0x40000000, address);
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
    return root;
}

private Result makeTask(ref PhysicalAllocator allocator, uint id)
{
    auto backing = &execution.backing[id];
    ulong userPt;
    auto root = makeAddressSpace(allocator, *backing, userPt);
    auto stack = root ? page(allocator, *backing, 4) : 0;
    if (!stack)
        return Result.exhausted;
    auto memory = &execution.memory[id];
    memory.initialize(&allocator, &updateUserPage, root, userPt, userBase + 0x10000, 0x40000000);
    ulong entry;
    auto result = loadUserImage(allocator, *memory, &encodeUserPage, entry);
    if (result != Result.ok)
        return result;
    tasks[id] = UserTask.init;
    tasks[id].cr3 = root;
    tasks[id].stack = stack + 4 * 4096;
    tasks[id].frame = cast(Frame*)(tasks[id].stack - Frame.sizeof);
    *tasks[id].frame = Frame.init;
    tasks[id].frame.rip = entry;
    tasks[id].frame.rsp = userBase + bootstrapStackTop;
    tasks[id].frame.cs = 0x23;
    tasks[id].frame.ss = 0x1b;
    tasks[id].frame.rflags = 0x202;
    tasks[id].frame.r12 = id + 1;
    return Result.ok;
}

void timer()
{
    // Remap and mask 8259, then enable only PIT IRQ0 at 100 Hz.
    port_out(0x20, 0x11);
    port_out(0xa0, 0x11);
    port_out(0x21, 0x20);
    port_out(0xa1, 0x28);
    port_out(0x21, 4);
    port_out(0xa1, 2);
    port_out(0x21, 1);
    port_out(0xa1, 1);
    port_out(0x21, 0xfe);
    port_out(0xa1, 0xff);
    port_out(0x43, 0x36);
    port_out(0x40, cast(ubyte)(11932 & 255));
    port_out(0x40, cast(ubyte)(11932 >> 8));
}

void runUsers(ref PhysicalAllocator allocator, BootInfo* info)
{
    if (execution.initialize(&systemServices, &makeTask) != Result.ok)
        panic("initial task policy");
    tables();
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
    timer();
    current = 0;
    tss.rsp0 = tasks[0].stack;
    enter_task(tasks[0].cr3, tasks[0].frame);
}

extern (C) void enter_task(ulong cr3, Frame* frame);

Frame* schedule(Frame* saved)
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
        tasks[current].frame.rax = completion.result;
        tasks[current].frame.rsi = completion.word;
        tasks[current].frame.rdx = completion.replyToken;
    }
    tss.rsp0 = tasks[current].stack;
    load_cr3(tasks[current].cr3);
    return tasks[current].frame;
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
    line("PASS task page tables and kernel stacks reclaimed on exit");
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
        panic("unexpected kernel interrupt");
    if (vector == 32)
    {
        ++ticks;
        ++tasks[current].ticks;
        execution.tick();
        port_out(0x20, 0x20);
        if (execution.hasPeer(current))
            ++preemptions;
        return schedule(frame);
    }
    ++tasks[current].syscalls;
    execution.invoke(current, frame.rax, frame.rdi, frame.rsi, frame.rdx);
    return schedule(frame);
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
    if (vector == 14)
    {
        uint access = error & 16 ? MapFlags.execute : error & 2 ? MapFlags.write : MapFlags.read;
        if (!(error & 1))
        {
            auto result = execution.handleUserFault(current, address, access);
            if (result == Result.ok)
                return frame;
            if (result == Result.wouldBlock)
                return schedule(frame);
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
    return schedule(frame);
}

extern (C) void fatal_exception(ulong* frame)
{
    panic("unhandled CPU exception");
}
