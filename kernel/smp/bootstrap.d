module kernel.smp.bootstrap;
import abi.bootinfo;
import abi.native;
import kernel.memory.physical;
import kernel.smp.manager;
import kernel.smp.work : workers;
import arch.target : bootstrapRamCeiling;
import arch.firmware.topology;
import drivers.uart.console;
import kernel.main : panic;
import core.atomic : atomicLoad, atomicStore;

alias Clock = ulong function() @nogc nothrow;
struct ApContext
{
    ulong stack, index;
}
// Shared lifecycle and stress logic. Launch mechanisms and clocks are supplied by arch/.
struct Bootstrap
{
    SmpManager manager;
    ApContext[64] contexts;
    SpinLock workLock;
    shared uint completed;
    ulong increments;
    void work() @nogc nothrow
    {
        foreach (i; 0 .. 10000)
        {
            workLock.lock();
            ++increments;
            workLock.unlock();
        }
    }

    void acknowledge(uint index) @nogc nothrow
    {
        work();
        if (workers.activate(index) == Result.ok && manager.acknowledge(index) == Result.ok)
            atomicStore(completed, 1U);
    }

    void run(ref PhysicalAllocator allocator, BootInfo* info, ulong bootId, ulong entry, StartCpu launch, Clock clock, ulong timeout) @nogc nothrow
    {
        if (manager.discover(bootId, true) != Result.ok)
            panic("SMP boot CPU registration");
        auto result = info.deviceTree ? fdtTopology(info.deviceTree, manager) : acpiTopology(info.acpi, manager);
        if (result != Result.ok)
            panic("SMP CPU topology");
        write("SMP discovered CPUs=");
        hex(manager.count);
        write("\n");
        if (manager.count == 1)
        {
            line("SMP uniprocessor configuration");
            return;
        }
        for (uint i = 1; i < manager.count; ++i)
        {
            ulong stack;
            if (allocator.allocate(4, stack, 4096, bootstrapRamCeiling) != Result.ok)
                panic("SMP stack allocation");
            contexts[i] = ApContext(stack + 16384, i);
            atomicStore(completed, 0U);
            auto started = manager.start(i, entry, stack + 16384, launch);
            if (started != Result.ok)
            {
                write("SMP launch error=");
                hex(cast(uint) started);
                write("\n");
                panic("hardware CPU start");
            }
            work();
            auto start = clock();
            while (!atomicLoad(completed))
                if (clock() - start > timeout)
                    panic("hardware CPU acknowledgement timeout");
            write("PASS AP online hardwareId=");
            hex(manager.cpus[i].hardwareId);
            write("\n");
        }
        if (manager.online() != manager.count || increments != (manager.count - 1) * 20000UL)
            panic("SMP shared lock stress");
        line("PASS hardware SMP startup and shared lock stress");
    }
}
