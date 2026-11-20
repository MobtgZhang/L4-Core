module arch.x86_64.smp;
import abi.bootinfo;
import abi.native;
import kernel.memory.physical;
import kernel.smp.manager;
import kernel.smp.work : workers;
import arch.cpu : cpu_relax;
import arch.firmware.topology;
import arch.x86_64.machine : cpu_id, read_cr3, read_msr;
import kernel.main : panic;
import drivers.uart.console;
import core.atomic : atomicLoad, atomicStore;
import core.volatile : volatileLoad, volatileStore;

extern (C) @nogc nothrow
{
    extern __gshared ubyte ap_begin, ap_end, ap_long, ap_jump, ap_gdtr, ap_gdt, ap_cr3, ap_stack, ap_entry;
    ulong timestamp();
    void arch_halt();
}
__gshared SmpManager cpuManager;
__gshared SpinLock workLock;
shared uint targetCpu, completed;
__gshared ulong increments, trampoline;
__gshared uint* lapic;

@nogc nothrow:
private void delay(ulong cycles)
{
    auto start = timestamp();
    while (timestamp() - start < cycles)
    {
    }
}

private bool waitIcr()
{
    auto start = timestamp();
    while (volatileLoad(lapic + 0x300 / 4) & (1 << 12))
        if (timestamp() - start > 1000000000)
            return false;
    return true;
}

private bool ipi(uint id, uint command)
{
    if (!waitIcr())
        return false;
    volatileStore(lapic + 0x310 / 4, id << 24);
    volatileStore(lapic + 0x300 / 4, command);
    return waitIcr();
}

private Result launch(ulong id, ulong entry, ulong context)
{
    if (id > 255 || entry >= 0x100000 || (entry & 4095))
        return Result.unsupported;
    atomicStore(targetCpu, cast(uint) context);
    atomicStore(completed, 0U);
    if (!ipi(cast(uint) id, 0xc500))
        return Result.io;
    delay(20000000);
    if (!ipi(cast(uint) id, 0x8500))
        return Result.io;
    delay(1000000);
    if (!ipi(cast(uint) id, 0x600 | cast(uint)(entry >> 12)))
        return Result.io;
    delay(1000000);
    if (!ipi(cast(uint) id, 0x600 | cast(uint)(entry >> 12)))
        return Result.io;
    return Result.ok;
}

private ulong offset(ubyte* symbol)
{
    return cast(ulong) symbol - cast(ulong)&ap_begin;
}

void initializeSmp(ref PhysicalAllocator allocator, BootInfo* info)
{
    if (cpuManager.discover(cpu_id(), true) != Result.ok)
        panic("boot CPU registration");
    auto result = acpiTopology(info.acpi, cpuManager);
    if (result != Result.ok)
        panic("ACPI MADT CPU topology");
    write("SMP discovered CPUs=");
    hex(cpuManager.count);
    write("\n");
    if (cpuManager.count == 1)
    {
        line("SMP uniprocessor configuration");
        return;
    }
    if (!info.apTrampoline || info.apTrampoline >= 0x100000)
        panic("AP trampoline allocation");
    trampoline = info.apTrampoline;
    ulong bytes = offset(&ap_end);
    if (bytes > 4096)
        panic("AP trampoline length");
    (cast(ubyte*) trampoline)[0 .. cast(size_t) bytes] = (&ap_begin)[0 .. cast(size_t) bytes];
    *cast(uint*)(trampoline + offset(&ap_jump)) = cast(uint)(trampoline + offset(&ap_long));
    *cast(uint*)(trampoline + offset(&ap_gdtr) + 2) = cast(uint)(trampoline + offset(&ap_gdt));
    ulong cr3 = read_cr3();
    if (cr3 >= 0x1_0000_0000UL)
        panic("AP CR3 exceeds 32-bit trampoline");
    *cast(ulong*)(trampoline + offset(&ap_cr3)) = cr3;
    *cast(ulong*)(trampoline + offset(&ap_entry)) = cast(ulong)&apMain;
    ulong apicMsr = read_msr(0x1b);
    if (apicMsr & (1 << 10))
        panic("x2APIC startup not implemented");
    lapic = cast(uint*)(apicMsr & 0xfffff000UL);
    volatileStore(lapic + 0xf0 / 4, volatileLoad(lapic + 0xf0 / 4) | 0x1ff);
    for (uint i = 1; i < cpuManager.count; ++i)
    {
        ulong stack;
        if (allocator.allocate(4, stack) != Result.ok)
            panic("AP stack allocation");
        *cast(ulong*)(trampoline + offset(&ap_stack)) = stack + 16384;
        if (cpuManager.start(i, trampoline, stack + 16384, &launch) != Result.ok)
            panic("INIT SIPI failed");
        foreach (iteration; 0 .. 10000)
        {
            workLock.lock();
            ++increments;
            workLock.unlock();
        }
        auto start = timestamp();
        while (!atomicLoad(completed))
            if (timestamp() - start > 3000000000UL)
                panic("AP startup timeout");
        write("PASS AP online hardwareId=");
        hex(cpuManager.cpus[i].hardwareId);
        write("\n");
    }
    if (cpuManager.online() != cpuManager.count || increments != (cpuManager.count - 1) * 20000UL)
        panic("AP shared lock stress");
    line("PASS hardware SMP startup and shared lock stress");
}

extern (C) void apMain()
{
    uint index = atomicLoad(targetCpu);
    for (uint i; i < 10000; ++i)
    {
        workLock.lock();
        ++increments;
        workLock.unlock();
    }
    if (workers.activate(index) != Result.ok || cpuManager.acknowledge(index) != Result.ok)
        arch_halt();
    atomicStore(completed, 1U);
    workers.run(index, &cpu_relax);
    arch_halt();
}
