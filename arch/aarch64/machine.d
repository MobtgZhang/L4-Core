module arch.aarch64.machine;
import abi.bootinfo;
import abi.native;
import kernel.task.execution;
import kernel.task.image : bootstrapStackTop, loadUserImage;
import kernel.task.backing : ContextFrames;
import arch.target : userBase = bootstrapUserBase, bootstrapRamCeiling;
import kernel.task.dispatch : userDispatch, userEntryStacks, UserDispatch;
import arch.aarch64.smp : bootstrap, a64_mpidr;
import core.atomic : atomicStore;
import kernel.task.services : systemServices;
import kernel.memory.virtual_ : MapFlags;
import arch.aarch64.memory : encodeUserPage, updateUserPage;
import kernel.memory.physical;
import kernel.memory.direct : buildDirectMap;
import kernel.memory.device;
import kernel.main : panic;
import drivers.uart.console;
import core.volatile : volatileLoad, volatileStore;

extern (C) @nogc nothrow
{
    void a64_vectors();
    void a64_enter(Frame* frame);
    void a64_install(ulong root, ulong directRoot);
    void a64_switch(ulong root);
    void a64_sync_executable(ulong physical, ulong bytes);
    void a64_timer();
    ulong a64_level();
    void arch_test_exit(uint code);
}
struct Frame
{
    ulong[31] x;
    ulong sp, pc, status;
    ulong tls, tlsReadOnly, fpcr, fpsr;
    ulong[64] vectorRegisters;
}

static assert(Frame.sizeof == 816);

struct UserTask
{
    ulong root;
    Frame frame;
    uint syscalls, ticks;
}

__gshared UserTask[Execution.taskLimit] tasks;
__gshared uint preemptions;
__gshared bool isolationPassed;
__gshared Execution execution;
private __gshared ulong kernelRoot, ramRoot;
private __gshared ubyte[UserDispatch.cpuLimit] gicTargets;
private enum uint userKickInterrupt = 1;
// Stage-1 descriptors with 4 KiB granules. MAIR index 0 is normal WB RAM;
// index 1 is device nGnRnE. PXN and UXN independently control execute access.
private enum ulong blockDescriptor = 1;
private enum ulong tableOrPage = 3;
private enum ulong deviceMemory = 1UL << 2;
private enum ulong innerShareable = 3UL << 8;
private enum ulong accessFlag = 1UL << 10;
private enum ulong privilegedExecuteNever = 1UL << 53;
private enum ulong userExecuteNever = 1UL << 54;

@nogc nothrow:
private ulong page(ref PhysicalAllocator allocator, ref ContextFrames backing, ulong pages = 1)
{
    ulong address;
    backing.allocate(allocator, pages, bootstrapRamCeiling, address);
    return address;
}

private ulong makeAddressSpace(ref PhysicalAllocator allocator, ref ContextFrames backing, out ulong leaf)
{
    ulong root = page(allocator, backing), middle = page(allocator, backing);
    leaf = page(allocator, backing);
    ulong top = page(allocator, backing);
    if (!root || !middle || !leaf || !top)
        return 0;
    (cast(ulong*) root)[0] = blockDescriptor | deviceMemory | accessFlag | privilegedExecuteNever | userExecuteNever; // Device nGnRnE, supervisor, PXN UXN.
    (cast(ulong*) root)[1] = 0x40000000UL | blockDescriptor | innerShareable | accessFlag | userExecuteNever; // Supervisor RAM block, EL0 execute never.
    (cast(ulong*) root)[userBase >> 30] = middle | tableOrPage;
    (cast(ulong*) middle)[0] = leaf | tableOrPage;
    // A 48-bit top level also covers virt's PCI high-MMIO aperture above
    // 512 GiB. Firmware may place modern VirtIO BARs in that aperture.
    (cast(ulong*) top)[0] = root | tableOrPage;
    foreach (window; deviceWindows[0 .. deviceWindowCount])
        for (ulong address = window.base & ~0x3fffffffUL; address < window.base + window.bytes; address += 0x40000000)
        {
            if (address == 0x40000000)
                continue;
            ulong topIndex = address >> 39;
            if (topIndex >= 512)
                panic("PCI aperture exceeds AArch64 address width");
            auto topEntries = cast(ulong*) top;
            if (!topEntries[topIndex])
            {
                auto table = page(allocator, backing);
                if (!table)
                    return 0;
                topEntries[topIndex] = table | tableOrPage;
            }
            auto directory = cast(ulong*)(topEntries[topIndex] & 0x0000fffffffff000UL);
            ulong slot = (address >> 30) & 511;
            if ((directory[slot] & 3) == tableOrPage)
                panic("PCI MMIO overlaps user aperture");
            directory[slot] = address | blockDescriptor | deviceMemory | accessFlag
                | privilegedExecuteNever | userExecuteNever;
        }
    return top;
}

private Result makeTask(ref PhysicalAllocator allocator, uint index)
{
    auto backing = &execution.backing[index];
    ulong leaf;
    auto top = makeAddressSpace(allocator, *backing, leaf);
    if (!top)
        return Result.exhausted;
    auto memory = &execution.memory[index];
    memory.initialize(&allocator, &updateUserPage, top, leaf, userBase + 0x10000, bootstrapRamCeiling);
    ulong entry;
    auto result = loadUserImage(allocator, *memory, &encodeUserPage, entry, &a64_sync_executable);
    if (result != Result.ok)
        return result;
    tasks[index] = UserTask.init;
    tasks[index].root = top;
    auto frame = &tasks[index].frame;
    *frame = Frame.init;
    frame.pc = entry;
    frame.sp = userBase + bootstrapStackTop;
    frame.x[19] = index + 1;
    return Result.ok;
}

private void timer(uint cpuIndex)
{
    auto distributor = cast(uint*) 0x08000000;
    auto cpu = cast(uint*) 0x08010000;
    gicTargets[cpuIndex] = volatileLoad(cast(ubyte*) distributor + 0x800);
    volatileStore(cast(ubyte*) distributor + 0x400 + userKickInterrupt, cast(ubyte) 0x70);
    volatileStore(cast(ubyte*) distributor + 0x400 + 30, cast(ubyte) 0x80);
    volatileStore(distributor + 0x100 / 4, 1U << 30);
    if (!cpuIndex)
        volatileStore(distributor, 1U);
    volatileStore(cpu + 4 / 4, 0xffU);
    volatileStore(cpu, 1U);
    a64_timer();
}

bool kickUserCpu(uint cpu)
{
    uint target = gicTargets[cpu];
    if (!target || (target & (target - 1)))
        return false;
    auto distributor = cast(uint*) 0x08000000;
    volatileStore(distributor + 0xf00 / 4, (target << 16) | userKickInterrupt);
    return true;
}

void runUsers(ref PhysicalAllocator allocator, BootInfo* info)
{
    if (execution.initialize(&systemServices, &makeTask) != Result.ok)
        panic("initial task policy");
    if (a64_level() != 4)
        panic("AArch64 expects firmware EL1");
    if (buildDirectMap(allocator, info, ramRoot) != Result.ok)
        panic("build supervisor direct RAM map");
    ContextFrames kernelBacking;
    ulong unusedLeaf;
    kernelRoot = makeAddressSpace(allocator, kernelBacking, unusedLeaf);
    if (!kernelRoot)
        panic("kernel page tables");
    execution.beginResourceAccounting(allocator);
    if (makeTask(allocator, 0) != Result.ok || makeTask(allocator, 1) != Result.ok)
        panic("bootstrap user task creation");
    timer(0);
    userDispatch.initialize(execution, bootstrap.manager.count);
    auto frame = entryFrame(0);
    activate(0, 0, frame);
    line("PASS AArch64 page tables, EL0 contexts and GICv2 timer prepared");
    atomicStore(userDispatch.ready, true);
    a64_boot_user(tasks[0].root, frame, ramRoot);
}

extern (C) void a64_boot_user(ulong root, Frame* frame, ulong directRoot) @nogc nothrow;

private Frame* entryFrame(uint cpu)
{
    auto stack = userEntryStacks[cpu][];
    return cast(Frame*)(stack.ptr + stack.length) - 1;
}

private void activate(uint cpu, uint next, Frame* frame)
{
    userDispatch.claim(execution, cpu, next);
    *frame = tasks[next].frame;
    Completion completion;
    if (execution.resume(next, completion))
    {
        frame.x[0] = completion.result;
        frame.x[1] = completion.word;
        frame.x[2] = completion.replyToken;
    }
}

void runSecondaryUsers(uint cpu)
{
    a64_install(kernelRoot, ramRoot);
    timer(cpu);
    userDispatch.lock.lock();
    uint next = cpu == 1 ? 1 : userDispatch.select(execution, cpu, UserDispatch.noTask);
    auto frame = entryFrame(cpu);
    activate(cpu, next, frame);
    a64_switch(tasks[next].root);
    userDispatch.lock.unlock();
    a64_enter(frame);
    panic("secondary user entry returned");
}

private void schedule(uint cpu, uint previous, Frame* saved)
{
    tasks[previous].frame = *saved;
    uint next = userDispatch.select(execution, cpu, previous);
    activate(cpu, next, saved);
    a64_switch(tasks[next].root);
}

extern (C) void kernel_users_finished()
{
    a64_switch(kernelRoot);
    execution.reapInactive(uint.max);
    if (!isolationPassed || !preemptions || !tasks[0].syscalls || !tasks[1].syscalls || !tasks[0].ticks || !tasks[1].ticks)
        panic("AArch64 userspace tests incomplete");
    if (!execution.testsPassed())
        panic("capability IPC hardware tests incomplete");
    if (!execution.resourcesReclaimed())
        panic("user memory and file exit reclamation");
    line("PASS user anonymous memory and file handles reclaimed on exit");
    line("PASS user image and stack frames reclaimed on exit");
    line("PASS task page tables reclaimed on exit");
    userDispatch.report(bootstrap.manager.count);
    line("PASS capability-checked cross-address-space IPC call/reply and timeout");
    line("PASS EL0 syscalls from both address spaces");
    write("PASS timer preemption switches=");
    hex(preemptions);
    write("\n");
    line("BOOT TEST PASS");
    arch_test_exit(0x10);
}

extern (C) void a64_dispatch(Frame* frame, ulong irq, ulong esr, ulong address)
{
    uint cpuIndex = bootstrap.manager.logicalId(a64_mpidr());
    if (cpuIndex == uint.max)
        panic("unregistered EL0 CPU");
    a64_switch(kernelRoot);
    auto cpu = cast(uint*) 0x08010000;
    uint acknowledged = irq ? volatileLoad(cpu + 0xc / 4) : 1023;
    uint interrupt = acknowledged & 1023;
    userDispatch.enterKernel(cpuIndex, interrupt == userKickInterrupt);
    userDispatch.lock.lock();
    scope (exit) userDispatch.lock.unlock();
    uint current = userDispatch.depart(execution, cpuIndex);
    scope (exit) schedule(cpuIndex, current, frame);
    if (irq)
    {
        if (interrupt == 1023)
            return;
        if (interrupt == userKickInterrupt)
        {
            volatileStore(cpu + 0x10 / 4, acknowledged);
            return;
        }
        if (interrupt != 30)
            panic("unexpected GIC interrupt");
        a64_timer();
        volatileStore(cpu + 0x10 / 4, acknowledged);
        ++tasks[current].ticks;
        if (execution.hasPeer(current))
            ++preemptions;
        return;
    }
    if (!execution.alive(current))
        return;
    ulong exceptionClass = esr >> 26;
    if (exceptionClass == 0x24 || exceptionClass == 0x20)
    {
        uint access = exceptionClass == 0x20 ? MapFlags.execute : esr & 64 ? MapFlags.write : MapFlags.read;
        // DFSC/IFSC 4..7 denote translation faults; permission faults must not
        // be reinterpreted as anonymous page allocation requests.
        if ((esr & 0x3c) == 4)
        {
            auto result = execution.handleUserFault(current, address, access);
            if (result == Result.ok || result == Result.wouldBlock)
                return;
        }
        if (address == 0x48000000 && (esr & 64) && current == 0)
        {
            isolationPassed = true;
            line("PASS user write to supervisor page rejected by hardware");
        }
        else
            line("User task terminated: invalid memory access");
        execution.stopFault(current);
        return;
    }
    if ((esr >> 26) != 0x15)
    {
        write("ESR=");
        hex(esr);
        write(" FAR=");
        hex(address);
        write("\n");
        line("PASS user CPU exception contained to its task");
        execution.stopFault(current);
        return;
    }
    ++tasks[current].syscalls;
    execution.invoke(current, cpuIndex, frame.x[8], frame.x[0], frame.x[1], frame.x[2]);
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
