module arch.riscv64.smp;
import abi.native;
import abi.bootinfo;
import kernel.smp.bootstrap;
import kernel.task.dispatch : userDispatch;
import arch.riscv64.machine : runSecondaryUsers;
import kernel.memory.physical;
import drivers.uart.console;

extern (C) @nogc nothrow
{
    long sbi_hart_start(ulong id, ulong entry, ulong context);
    long sbi_user_kick(ulong mask, ulong base);
    ulong riscv_time();
    void riscv_ap_entry();
    void arch_halt();
}
__gshared Bootstrap bootstrap;
@nogc nothrow:
private ulong clock()
{
    return riscv_time();
}

private Result launch(ulong id, ulong entry, ulong index)
{
    long result = sbi_hart_start(id, entry, cast(ulong)&bootstrap.contexts[index]);
    if (result)
    {
        write("SBI hart_start result=");
        hex(cast(ulong) result);
        write("\n");
    }
    return result == 0 ? Result.ok : Result.unsupported;
}

void initializeSmp(ref PhysicalAllocator allocator, BootInfo* info)
{
    bootstrap.run(allocator, info, info.bootCpu, cast(ulong)&riscv_ap_entry, &launch, &clock, 30000000);
}

bool kickUserCpu(uint cpu)
{
    return sbi_user_kick(1, bootstrap.manager.cpus[cpu].hardwareId) == 0;
}

extern (C) void riscv_ap_main(ApContext* context)
{
    uint cpu = cast(uint) context.index;
    bootstrap.acknowledge(cpu);
    if (userDispatch.awaitStart(cpu))
        runSecondaryUsers(cpu);
    arch_halt();
}
