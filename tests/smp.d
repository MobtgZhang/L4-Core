module tests.smp;

import abi.native;
import arch.clock : readCounter, counterFrequency;
import kernel.smp.work;
import drivers.uart.console : line;
import kernel.main : panic;

private Result checksum(uint cpu, ulong argument, out ulong output) @nogc nothrow
{
    output = argument;
    foreach (i; 0 .. 10000)
        output = (output ^ (i + cpu)) * 0x100000001b3UL;
    return Result.ok;
}

void smpWorkTest() @nogc nothrow
{
    uint count = workers.online();
    if (count == 1)
        return;
    // Submit to all APs before collecting so jobs can execute concurrently.
    foreach (round; 0 .. 16)
    {
        ulong[64] tickets;
        for (uint cpu = 1; cpu < count; ++cpu)
            if (workers.submit(cpu, &checksum, round, tickets[cpu]) != Result.ok)
                panic("SMP work submission");
        for (uint cpu = 1; cpu < count; ++cpu)
        {
            Result result;
            ulong output, expected;
            ulong start = readCounter();
            Result collection;
            while ((collection = workers.collect(cpu, tickets[cpu], result, output)) == Result.wouldBlock)
                if (readCounter() - start > counterFrequency() * 3)
                    panic("SMP work completion timeout");
            checksum(cpu, round, expected);
            if (collection != Result.ok || result != Result.ok || output != expected)
                panic("SMP work result");
        }
    }
    line("PASS SMP concurrent work dispatch and completion");
}
