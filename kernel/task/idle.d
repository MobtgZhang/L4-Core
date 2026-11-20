module kernel.task.idle;

import arch.clock : readCounter, counterFrequency;
import arch.cpu : cpu_relax;
import kernel.task.execution;

/** Bootstrap idle policy for the serialized, polled kernel. No task can
 * modify endpoints concurrently with this loop. Derive timeout ticks from the
 * monotonic platform clock while user interrupts are masked. This keeps IPC
 * deadlines progressing when every user task is blocked, including after the
 * peer exits. Drivers currently complete IO synchronously; interrupt-driven
 * services will require an interruptible architecture idle context instead.
 */
uint waitForRunnable(ref Execution execution, uint previous) @nogc nothrow
{
    ulong period = counterFrequency() / 100;
    ulong last = readCounter();
    while (true)
    {
        bool live;
        foreach (index; 0 .. execution.capabilities.length)
            live |= execution.alive(cast(uint) index);
        if (!live)
            return uint.max;
        ulong now = readCounter();
        if (now - last >= period)
        {
            // Bound catch-up work after a host pause; expiration is absolute in
            // scheduler ticks and does not need one iteration per lost tick.
            execution.advance((now - last) / period);
            last = now - (now - last) % period;
        }
        uint next = execution.next(previous);
        if (next != uint.max)
            return next;
        cpu_relax();
    }
}
