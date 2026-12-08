module arch.aarch64.smp;
import abi.native;
import abi.bootinfo;
import kernel.smp.bootstrap;
import kernel.task.dispatch : userDispatch;
import arch.aarch64.machine : runSecondaryUsers;
import kernel.memory.physical;
import drivers.uart.console;

extern (C) @nogc nothrow
{
    long psci_cpu_on(ulong id, ulong entry, ulong context);
    ulong a64_time();
    ulong a64_frequency();
    ulong a64_mpidr();
    void a64_ap_entry();
    void a64_prepare_context(void* context);
    void arch_halt();
}
__gshared Bootstrap bootstrap;
struct StartContext
{
    ulong stack, context, ttbr0, tcr, mair, sctlr, ttbr1, vbar;
}

align(64) __gshared StartContext[64] startContexts;
@nogc nothrow:
private ulong clock()
{
    return a64_time();
}

private Result launch(ulong id, ulong entry, ulong index)
{
    auto context = &startContexts[index];
    context.stack = bootstrap.contexts[index].stack;
    context.context = cast(ulong)&bootstrap.contexts[index];
    a64_prepare_context(context);
    long result = psci_cpu_on(id, entry, cast(ulong) context);
    if (result)
    {
        write("PSCI CPU_ON result=");
        hex(cast(ulong) result);
        write("\n");
    }
    return result == 0 ? Result.ok : Result.unsupported;
}

void initializeSmp(ref PhysicalAllocator allocator, BootInfo* info)
{
    bootstrap.run(allocator, info, a64_mpidr(), cast(ulong)&a64_ap_entry, &launch, &clock, a64_frequency() * 3);
}

extern (C) void a64_ap_main(ApContext* context)
{
    uint cpu = cast(uint) context.index;
    bootstrap.acknowledge(cpu);
    if (userDispatch.awaitStart(cpu))
        runSecondaryUsers(cpu);
    arch_halt();
}
