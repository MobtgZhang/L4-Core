module kernel.smp.manager;
import abi.native;
import core.atomic : atomicLoad, atomicStore, cas, MemoryOrder;
public import kernel.sync : SpinLock;

enum CpuState : uint
{
    absent,
    discovered,
    starting,
    online,
    failed,
    stopped
}

struct Cpu
{
    ulong hardwareId;
    shared uint state;
    ulong stackTop;
    ulong switches;
}

alias StartCpu = Result function(ulong hardwareId, ulong entry, ulong context) @nogc nothrow;
struct SmpManager
{
    Cpu[64] cpus;
    uint count;
    uint logicalId(ulong hardwareId) const @nogc nothrow
    {
        foreach (uint index; 0 .. count)
            if (cpus[index].hardwareId == hardwareId)
                return index;
        return uint.max;
    }

    Result discover(ulong id, bool boot = false) @nogc nothrow
    {
        for (uint i; i < count; ++i)
            if (cpus[i].hardwareId == id)
                return Result.busy;
        if (count == cpus.length)
            return Result.exhausted;
        cpus[count].hardwareId = id;
        atomicStore(cpus[count].state, cast(uint)(boot ? CpuState.online : CpuState.discovered));
        ++count;
        return Result.ok;
    }

    Result start(uint index, ulong entry, ulong stackTop, StartCpu launch) @nogc nothrow
    {
        if (index >= count || !entry || !stackTop || (stackTop & 15))
            return Result.invalid;
        if (launch is null)
            return Result.unsupported;
        if (!cas(&cpus[index].state, cast(uint) CpuState.discovered, cast(uint) CpuState.starting))
            return Result.busy;
        cpus[index].stackTop = stackTop;
        auto e = launch(cpus[index].hardwareId, entry, index);
        if (e != Result.ok)
            atomicStore(cpus[index].state, cast(uint) CpuState.failed);
        return e;
    }

    Result acknowledge(uint index) @nogc nothrow
    {
        if (index >= count)
            return Result.invalid;
        return cas(&cpus[index].state, cast(uint) CpuState.starting, cast(uint) CpuState.online) ? Result.ok
            : Result.busy;
    }

    uint online() @nogc nothrow
    {
        uint result;
        for (uint i; i < count; ++i)
            if (atomicLoad(cpus[i].state) == cast(uint) CpuState.online)
                ++result;
        return result;
    }
}
