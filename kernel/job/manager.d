module kernel.job.manager;

import abi.native;

/**
 * Bounded job records and lifecycle states. This is the policy skeleton for
 * a future user-space process/job manager; the SMP work mailboxes remain the
 * only executable kernel-job transport in the bootstrap path.
 */
enum JobState : ubyte
{
    vacant,
    queued,
    assigned,
    running,
    completed,
    failed,
    cancelled
}

struct Job
{
    ulong id;
    ulong owner;
    ulong argument;
    ulong result;
    ulong deadline;
    uint cpu;
    JobState state;
}

struct JobManager
{
    Job[64] jobs;
    ulong sequence;

    Result submit(ulong owner, ulong argument, ulong deadline, out ulong id) @nogc nothrow
    {
        id = 0;
        if (!owner)
            return Result.invalid;
        if (sequence == ulong.max)
            return Result.exhausted;
        for (uint i; i < jobs.length; ++i)
            if (jobs[i].state == JobState.vacant)
            {
                jobs[i] = Job(++sequence, owner, argument, 0, deadline, 0, JobState.queued);
                id = jobs[i].id;
                return Result.ok;
            }
        return Result.exhausted;
    }

    private Job* find(ulong id) @nogc nothrow
    {
        if (!id)
            return null;
        foreach (ref job; jobs)
            if (job.id == id)
                return &job;
        return null;
    }

    Result assign(ulong id, uint cpu) @nogc nothrow
    {
        if (!cpu || cpu >= 64)
            return Result.invalid;
        auto job = find(id);
        if (job is null)
            return Result.stale;
        if (job.state != JobState.queued)
            return Result.busy;
        job.cpu = cpu;
        job.state = JobState.assigned;
        return Result.ok;
    }

    Result begin(ulong id) @nogc nothrow
    {
        auto job = find(id);
        if (job is null)
            return Result.stale;
        if (job.state != JobState.assigned || !job.cpu)
            return Result.busy;
        job.state = JobState.running;
        return Result.ok;
    }

    Result complete(ulong id, ulong result) @nogc nothrow
    {
        auto job = find(id);
        if (job is null)
            return Result.stale;
        if (job.state != JobState.running && job.state != JobState.assigned)
            return Result.busy;
        job.result = result;
        job.state = JobState.completed;
        return Result.ok;
    }

    Result fail(ulong id, ulong result) @nogc nothrow
    {
        auto job = find(id);
        if (job is null)
            return Result.stale;
        if (job.state == JobState.completed || job.state == JobState.failed
                || job.state == JobState.cancelled)
            return Result.busy;
        job.result = result;
        job.state = JobState.failed;
        return Result.ok;
    }

    /** A running job is not cancellable; its argument must remain valid until
     * completion, matching the SMP mailbox contract. */
    Result cancel(ulong id) @nogc nothrow
    {
        auto job = find(id);
        if (job is null)
            return Result.stale;
        if (job.state != JobState.queued && job.state != JobState.assigned)
            return Result.busy;
        job.result = cast(ulong)-cast(long) Result.cancelled;
        job.state = JobState.cancelled;
        return Result.ok;
    }

    /** Owner-scoped variants prevent one submitter from mutating another job. */
    Result assignOwned(ulong owner, ulong id, uint cpu) @nogc nothrow
    {
        auto job = find(id);
        if (job is null)
            return Result.stale;
        if (job.owner != owner)
            return Result.denied;
        return assign(id, cpu);
    }

    Result beginOwned(ulong owner, ulong id) @nogc nothrow
    {
        auto job = find(id);
        if (job is null)
            return Result.stale;
        if (job.owner != owner)
            return Result.denied;
        return begin(id);
    }

    Result completeOwned(ulong owner, ulong id, ulong result) @nogc nothrow
    {
        auto job = find(id);
        if (job is null)
            return Result.stale;
        if (job.owner != owner)
            return Result.denied;
        return complete(id, result);
    }

    Result failOwned(ulong owner, ulong id, ulong result) @nogc nothrow
    {
        auto job = find(id);
        if (job is null)
            return Result.stale;
        if (job.owner != owner)
            return Result.denied;
        return fail(id, result);
    }

    Result cancelOwned(ulong owner, ulong id) @nogc nothrow
    {
        auto job = find(id);
        if (job is null)
            return Result.stale;
        if (job.owner != owner)
            return Result.denied;
        return cancel(id);
    }

    Result reapOwned(ulong owner, ulong id) @nogc nothrow
    {
        auto job = find(id);
        if (job is null)
            return Result.stale;
        if (job.owner != owner)
            return Result.denied;
        return reap(id);
    }

    Result stateOf(ulong id, out JobState state) @nogc nothrow
    {
        state = JobState.vacant;
        auto job = find(id);
        if (job is null)
            return Result.stale;
        state = job.state;
        return Result.ok;
    }

    Result resultOf(ulong id, out ulong result) @nogc nothrow
    {
        result = 0;
        auto job = find(id);
        if (job is null)
            return Result.stale;
        result = job.result;
        return Result.ok;
    }

    /** Reclaim all terminal jobs of one owner and cancel its queued/assigned
     * jobs. A running job cannot be reclaimed; its argument still belongs to
     * another execution context and must remain valid until completion. */
    Result reapOwner(ulong owner) @nogc nothrow
    {
        if (!owner)
            return Result.invalid;
        foreach (ref job; jobs)
            if (job.owner == owner && job.state == JobState.running)
                return Result.busy;
        foreach (ref job; jobs)
            if (job.owner == owner)
                job = Job.init;
        return Result.ok;
    }

    Result expire(ulong now) @nogc nothrow
    {
        uint cancelled;
        foreach (ref job; jobs)
            if ((job.state == JobState.queued || job.state == JobState.assigned)
                    && job.deadline != 0 && job.deadline <= now)
            {
                job.result = cast(ulong)-cast(long) Result.cancelled;
                job.state = JobState.cancelled;
                ++cancelled;
            }
        return Result.ok;
    }

    uint count(JobState state) const @nogc nothrow
    {
        uint total;
        foreach (job; jobs)
            if (job.state == state)
                ++total;
        return total;
    }

    /** Free a completed, failed or cancelled record. Queued and running jobs
     * remain owned by their submitter. */
    Result reap(ulong id) @nogc nothrow
    {
        auto job = find(id);
        if (job is null)
            return Result.stale;
        if (job.state != JobState.completed && job.state != JobState.failed
                && job.state != JobState.cancelled)
            return Result.busy;
        *job = Job.init;
        return Result.ok;
    }
}
