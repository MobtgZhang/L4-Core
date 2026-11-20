module arch.riscv64.smp;
import abi.native;
import abi.bootinfo;
import kernel.smp.bootstrap;
import kernel.smp.work : workers;
import arch.cpu : cpu_relax;
import kernel.memory.physical;
import drivers.uart.console;

extern (C) @nogc nothrow
{
    long sbi_hart_start(ulong id, ulong entry, ulong context);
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

extern (C) void riscv_ap_main(ApContext* context)
{
    bootstrap.acknowledge(cast(uint) context.index);
    workers.run(cast(uint) context.index, &cpu_relax);
    arch_halt();
}
