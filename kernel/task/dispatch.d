module kernel.task.dispatch;

import arch.clock : readCounter, counterFrequency;
import arch.cpu : cpu_relax;
import arch.platform : finishOnKernelStack, kickUserCpu;
import core.atomic : atomicLoad, atomicStore;
import drivers.uart.console;
import kernel.main : panic, verifyDirectMap;
import kernel.smp.work : workers;
import kernel.sync : SpinLock;
import kernel.task.execution : Execution;
import kernel.task.model : ThreadState;

version (X86_64)
    extern (C) void x86_idle_irq_window() @nogc nothrow;

struct UserDispatch
{
    enum cpuLimit = 64;
    enum noTask = uint.max;

    SpinLock lock;
    shared bool ready;
    private ulong tickPeriod, lastTick, executedCpus;
    private uint[cpuLimit] current;
    private shared bool[cpuLimit] userRootLive;
    private shared uint[cpuLimit] kickEntries;
    private ulong kickTimeout;
    private uint acknowledgedKicks;
    private uint migrations;

    void initialize(ref Execution execution, uint cpus) @nogc nothrow
    {
        current[] = noTask;
        execution.onlineCpus = cpus == 64 ? ulong.max : (1UL << cpus) - 1;
        kickTimeout = counterFrequency();
        tickPeriod = kickTimeout / 100;
        lastTick = readCounter();
        if (cpus > 1)
            execution.scheduler.threads[2].state = ThreadState.running;
    }

    bool awaitStart(uint cpu) @nogc nothrow
    {
        while (workers.poll(cpu))
        {
            if (atomicLoad(ready))
                return true;
            cpu_relax();
        }
        return false;
    }

    void claim(ref Execution execution, uint cpu, uint task) @nogc nothrow
    {
        if (execution.onCpu[task] || current[cpu] != noTask)
            panic("duplicate CPU or task execution ownership");
        execution.onCpu[task] = true;
        current[cpu] = task;
        auto thread = &execution.scheduler.threads[task + 1];
        if (thread.lastCpu != noTask && thread.lastCpu != cpu)
            ++migrations;
        thread.lastCpu = cpu;
        atomicStore(userRootLive[cpu], true);
    }

    void enterKernel(uint cpu, bool fromKick = false) @nogc nothrow
    {
        if (fromKick)
            atomicStore(kickEntries[cpu], atomicLoad(kickEntries[cpu]) + 1);
        atomicStore(userRootLive[cpu], false);
    }

    ulong ownerMask(uint task, uint cpu) @nogc nothrow
    {
        if (cpu >= cpuLimit || current[cpu] != task)
            panic("remote execution owner missing");
        return 1UL << cpu;
    }

    void quiesce(uint task, uint cpu) @nogc nothrow
    {
        quiesceMany(ownerMask(task, cpu));
    }

    void quiesceMany(ulong targets) @nogc nothrow
    {
        uint[cpuLimit] previous;
        ulong pending, kicked;
        ulong started = readCounter();
        foreach (uint cpu; 0 .. cpuLimit)
            if ((targets & (1UL << cpu)) && atomicLoad(userRootLive[cpu]))
            {
                previous[cpu] = atomicLoad(kickEntries[cpu]);
                pending |= 1UL << cpu;
                if (kickUserCpu(cpu))
                    kicked |= 1UL << cpu;
            }
        foreach (uint cpu; 0 .. cpuLimit)
            if (pending & (1UL << cpu))
            {
                while (atomicLoad(userRootLive[cpu]))
                {
                    if (readCounter() - started >= kickTimeout)
                        panic("remote user CPU failed to quiesce");
                    cpu_relax();
                }
                if ((kicked & (1UL << cpu)) && atomicLoad(kickEntries[cpu]) != previous[cpu])
                    ++acknowledgedKicks;
            }
    }

    uint depart(ref Execution execution, uint cpu) @nogc nothrow
    {
        uint task = current[cpu];
        if (task == noTask || !execution.onCpu[task])
            panic("user trap without execution ownership");
        current[cpu] = noTask;
        execution.onCpu[task] = false;
        executedCpus |= 1UL << cpu;
        verifyDirectMap();
        advanceClock(execution, cpu);
        return task;
    }

    private void advanceClock(ref Execution execution, uint cpu) @nogc nothrow
    {
        if (cpu != 0)
            return;
        ulong elapsed = readCounter() - lastTick;
        ulong periods = elapsed / tickPeriod;
        if (periods)
        {
            lastTick += periods * tickPeriod;
            execution.advance(periods);
        }
    }

    uint select(ref Execution execution, uint cpu, uint previous) @nogc nothrow
    {
        execution.reapInactive(noTask);
        uint next = execution.next(previous, cpu);
        while (next == noTask)
        {
            bool live;
            foreach (uint task; 0 .. Execution.taskLimit)
                live |= execution.alive(task) || execution.onCpu[task];
            if (!live && cpu == 0)
            {
                finishOnKernelStack();
                panic("kernel finish returned");
            }
            lock.unlock();
            version (X86_64)
            {
                if (cpu == 0)
                    x86_idle_irq_window();
                else
                    cpu_relax();
            }
            else
                cpu_relax();
            lock.lock();
            advanceClock(execution, cpu);
            next = execution.next(noTask, cpu);
        }
        return next;
    }

    void report(uint cpus) @nogc nothrow
    {
        if (cpus == 1)
            return;
        if (!(executedCpus & 1) || !(executedCpus & ~1UL) || !migrations)
            panic("userspace execution and migration across BSP and AP did not complete");
        write("PASS userspace executed on CPU mask=");
        hex(executedCpus);
        write(" migrations=");
        hex(migrations);
        write("\n");
        if (!acknowledgedKicks)
            panic("remote user CPU kick test incomplete");
        line("PASS remote user CPU quiesced and local translations invalidated");
    }
}

__gshared UserDispatch userDispatch;
align(16) __gshared ubyte[16 * 1024][UserDispatch.cpuLimit] userEntryStacks;
