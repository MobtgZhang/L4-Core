module arch.loongarch64.smp;
import abi.native;
import abi.bootinfo;
import kernel.smp.bootstrap;
import kernel.task.dispatch : userDispatch;
import arch.loongarch64.machine : runSecondaryUsers;
import kernel.memory.physical;

extern (C) @nogc nothrow
{
    ulong la_time();
    ulong la_cpu_id();
    ulong la_frequency();
    void la_mail(ulong cpu, ulong box, ulong value);
    void la_user_kick(ulong id);
    void la_ap_entry();
    void arch_halt();
}
__gshared Bootstrap bootstrap;
extern (C) __gshared ApContext* la_ap_context;
@nogc nothrow:
private ulong clock()
{
    return la_time();
}

private Result launch(ulong id, ulong entry, ulong index)
{
    if (id > 1023)
        return Result.unsupported;
    la_ap_context = &bootstrap.contexts[index];
    // EDK2's parked APs consume mailbox 0 as their next instruction address.
    la_mail(id, 0, entry);
    return Result.ok;
}

void initializeSmp(ref PhysicalAllocator allocator, BootInfo* info)
{
    bootstrap.run(allocator, info, la_cpu_id(), cast(ulong)&la_ap_entry, &launch, &clock, la_frequency() * 3);
}

bool kickUserCpu(uint cpu)
{
    la_user_kick(bootstrap.manager.cpus[cpu].hardwareId);
    return true;
}

extern (C) void la_ap_main(ApContext* context)
{
    uint cpu = cast(uint) context.index;
    bootstrap.acknowledge(cpu);
    if (userDispatch.awaitStart(cpu))
        runSecondaryUsers(cpu);
    arch_halt();
}
