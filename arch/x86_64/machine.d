module arch.x86_64.machine;
import abi.bootinfo;
import abi.native;
import kernel.task.execution;
import kernel.task.idle : waitForRunnable;
import kernel.task.services : systemServices;
import kernel.memory.virtual_ : MapFlags;
import arch.x86_64.memory : updateUserPage;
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
    extern __gshared ubyte user_program_begin, user_program_end;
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
    bool alive;
    uint syscalls, ticks;
}

__gshared UserTask[2] tasks;
__gshared uint current, preemptions, ticks;
__gshared bool isolationPassed;
__gshared Execution execution;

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

ulong page(ref PhysicalAllocator allocator, ulong count = 1)
{
    ulong address;
    if (allocator.allocate(count, address, 4096, 0x40000000) != Result.ok)
        panic("low memory for page tables");
    (cast(ubyte*) address)[0 .. cast(size_t)(4096 * count)] = 0;
    return address;
}

void makeTask(ref PhysicalAllocator allocator, uint id)
{
    ulong root = page(allocator), pdpt = page(allocator), kernelPd = page(allocator), userPd = page(allocator), userPt = page(
            allocator);
    auto pml4 = cast(ulong*) root;
    pml4[0] = pdpt | userTable;
    (cast(ulong*) pdpt)[0] = kernelPd | present | writable;
    (cast(ulong*) pdpt)[1] = userPd | userTable;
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
                pml4[topIndex] = page(allocator) | present | writable;
            auto directory = cast(ulong*)(pml4[topIndex] & 0x000ffffffffff000UL);
            ulong upper = (address >> 30) & 511;
            if (!(directory[upper] & present))
                directory[upper] = page(allocator) | present | writable;
            auto entries = cast(ulong*)(directory[upper] & 0x000ffffffffff000UL);
            ulong slot = (address >> 21) & 511;
            if (entries[slot] & userAccessible)
                panic("PCI MMIO overlaps user aperture");
            entries[slot] = address | present | writable | largePage | noExecute | (1UL << 4) | (1UL << 3);
        }
    ulong code = page(allocator, 4), stack = page(allocator);
    auto length = cast(size_t)(&user_program_end - &user_program_begin);
    if (length > 16384)
        panic("user code page too small");
    (cast(ubyte*) code)[0 .. length] = (&user_program_begin)[0 .. length];
    foreach (index; 0 .. 4)
        (cast(ulong*) userPt)[index] = (code + index * 4096) | present | userAccessible; // RX, user.
    (cast(ulong*) userPt)[8] = stack | userTable | noExecute; // Pages 4..7 remain unmapped guards.
    auto memory = &execution.memory[id];
    memory.initialize(&allocator, &updateUserPage, root, userPt, 0x40000000 + 0x10000, 0x40000000);
    if (memory.track(0x40000000, code, 4, MapFlags.read | MapFlags.execute) != Result.ok
            || memory.track(0x40008000, stack, 1, MapFlags.read | MapFlags.write) != Result.ok)
        panic("initial user memory ownership");
    tasks[id].cr3 = root;
    tasks[id].stack = page(allocator, 4) + 4 * 4096;
    tasks[id].frame = cast(Frame*)(tasks[id].stack - Frame.sizeof);
    *tasks[id].frame = Frame.init;
    tasks[id].frame.rip = 0x40000000;
    tasks[id].frame.rsp = 0x40009000;
    tasks[id].frame.cs = 0x23;
    tasks[id].frame.ss = 0x1b;
    tasks[id].frame.rflags = 0x202;
    tasks[id].frame.r12 = id + 1;
    tasks[id].alive = true;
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
    if (execution.initialize(&systemServices) != Result.ok)
        panic("initial task policy");
    tables();
    makeTask(allocator, 0);
    makeTask(allocator, 1);
    execution.beginResourceAccounting(allocator);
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
    tasks[current].frame = saved;
    uint next = execution.next(current);
    if (next == uint.max)
        next = waitForRunnable(execution, current);
    if (next == uint.max)
    {
        finish();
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

void finish()
{
    if (!isolationPassed || !tasks[0].syscalls || !tasks[1].syscalls || !preemptions || !tasks[0].ticks || !tasks[1]
            .ticks)
        panic("userspace/preemption/isolation test incomplete");
    if (!execution.testsPassed())
        panic("capability IPC hardware tests incomplete");
    if (!execution.resourcesReclaimed())
        panic("user memory and file exit reclamation");
    line("PASS user anonymous memory and file handles reclaimed on exit");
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
        if (tasks[current ^ 1].alive)
            ++preemptions;
        return schedule(frame);
    }
    ++tasks[current].syscalls;
    execution.invoke(current, frame.rax, frame.rdi, frame.rsi, frame.rdx);
    tasks[current].alive = execution.alive(current);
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
        if (!(error & 1) && execution.memory[current].fault(address, access) == Result.ok)
            return frame;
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
    tasks[current].alive = false;
    execution.stopFault(current);
    return schedule(frame);
}

extern (C) void fatal_exception(ulong* frame)
{
    panic("unhandled CPU exception");
}
