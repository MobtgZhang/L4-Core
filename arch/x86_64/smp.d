module arch.x86_64.smp;
import abi.bootinfo;
import abi.native;
import kernel.memory.physical;
import kernel.smp.manager;
import kernel.smp.work : workers;
import kernel.task.dispatch : userDispatch;
import arch.firmware.topology;
import arch.x86_64.machine : cpu_id, read_cr3, read_msr, runSecondaryUsers;
import kernel.memory.device : retainDeviceWindow;
import kernel.main : panic;
import drivers.uart.console;
import arch.clock : counterFrequency;
import arch.target : bootstrapRamCeiling;
import core.atomic : atomicLoad, atomicStore;
import core.volatile : volatileLoad, volatileStore;

extern (C) @nogc nothrow
{
    extern __gshared ubyte ap_begin, ap_end, ap_long, ap_jump, ap_gdtr, ap_gdt, ap_cr3, ap_stack, ap_entry;
    ulong timestamp();
    bool has_x2apic();
    void write_msr(uint register, ulong value);
    void arch_halt();
}
__gshared SmpManager cpuManager;
__gshared SpinLock workLock;
shared uint targetCpu, completed;
__gshared ulong increments, trampoline;
__gshared uint* lapic;
private __gshared bool x2apic;

private enum uint apicBaseMsr = 0x1b, x2IdMsr = 0x802, x2SvrMsr = 0x80f, x2IcrMsr = 0x830;
private enum ulong apicEnabled = 1UL << 11, x2Enabled = 1UL << 10;

@nogc nothrow:
private uint localApicRead(uint register)
{
    return x2apic ? cast(uint) read_msr(0x800 + register / 16) : volatileLoad(lapic + register / 4);
}

private void localApicWrite(uint register, uint value)
{
    if (x2apic)
        write_msr(0x800 + register / 16, value);
    else
        volatileStore(lapic + register / 4, value);
}

uint logicalCpu()
{
    ulong id = x2apic ? read_msr(x2IdMsr) : cpu_id();
    foreach (uint index; 0 .. cpuManager.count)
        if (cpuManager.cpus[index].hardwareId == id)
            return index;
    panic("unregistered user CPU");
    return uint.max;
}

void enableLocalApic()
{
    if (x2apic)
        write_msr(apicBaseMsr, read_msr(apicBaseMsr) | apicEnabled | x2Enabled);
    localApicWrite(0xf0, localApicRead(0xf0) | 0x1ff);
}

uint calibrateLocalTimer()
{
    localApicWrite(0x3e0, 3);
    localApicWrite(0x320, (1 << 16) | 32);
    localApicWrite(0x380, uint.max);
    delay(counterFrequency() / 100);
    return uint.max - localApicRead(0x390);
}

void startLocalTimer(uint count)
{
    localApicWrite(0x3e0, 3);
    localApicWrite(0x320, (1 << 17) | 32);
    localApicWrite(0x380, count);
}

void ackLocalTimer()
{
    localApicWrite(0xb0, 0);
}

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
    auto timeout = counterFrequency();
    while (volatileLoad(lapic + 0x300 / 4) & (1 << 12))
        if (timestamp() - start > timeout)
            return false;
    return true;
}

private bool ipi(uint id, uint command)
{
    if (x2apic)
    {
        write_msr(x2IcrMsr, (cast(ulong) id << 32) | command);
        return true;
    }
    if (!waitIcr())
        return false;
    volatileStore(lapic + 0x310 / 4, id << 24);
    volatileStore(lapic + 0x300 / 4, command);
    return waitIcr();
}

enum uint userKickVector = 0xf0;

bool kickUserCpu(uint cpu)
{
    return ipi(cast(uint) cpuManager.cpus[cpu].hardwareId, userKickVector);
}

private Result launch(ulong id, ulong entry, ulong context)
{
    if (id >= uint.max || (!x2apic && id >= 255) || !entry || entry >= 0x100000 || (entry & 4095))
        return Result.unsupported;
    auto frequency = counterFrequency();
    atomicStore(targetCpu, cast(uint) context);
    atomicStore(completed, 0U);
    if (!ipi(cast(uint) id, 0xc500))
        return Result.io;
    delay(frequency / 100);
    if (!ipi(cast(uint) id, 0x8500))
        return Result.io;
    delay(frequency / 5000);
    if (!ipi(cast(uint) id, 0x600 | cast(uint)(entry >> 12)))
        return Result.io;
    delay(frequency / 5000);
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
    ulong apicMsr = read_msr(apicBaseMsr);
    if (!(apicMsr & apicEnabled))
        panic("local APIC disabled");
    x2apic = (apicMsr & x2Enabled) != 0;
    if (!x2apic && has_x2apic())
    {
        write_msr(apicBaseMsr, apicMsr | x2Enabled);
        x2apic = true;
    }
    if (x2apic)
    {
        write_msr(x2SvrMsr, read_msr(x2SvrMsr) | 0x1ff);
        line("PASS x86 local APIC mode x2APIC");
    }
    else
    {
        lapic = cast(uint*)(apicMsr & 0x000f_ffff_ffff_f000UL);
        if (retainDeviceWindow(cast(ulong) lapic, 4096) != Result.ok)
            panic("retain local APIC MMIO");
        volatileStore(lapic + 0xf0 / 4, volatileLoad(lapic + 0xf0 / 4) | 0x1ff);
        line("PASS x86 local APIC mode xAPIC");
    }
    if (cpuManager.discover(x2apic ? read_msr(x2IdMsr) : cpu_id(), true) != Result.ok)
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
    for (uint i = 1; i < cpuManager.count; ++i)
    {
        ulong stack;
        if (allocator.allocate(4, stack, 4096, bootstrapRamCeiling) != Result.ok)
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
        auto start = timestamp(), timeout = counterFrequency();
        while (!atomicLoad(completed))
            if (timestamp() - start > timeout)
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
    if (userDispatch.awaitStart(index))
        runSecondaryUsers(index);
    arch_halt();
}
