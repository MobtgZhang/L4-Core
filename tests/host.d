module tests.host;
import tests.contracts;
import kernel.smp.manager;
import boot.common.elf;
import abi.native;
import kernel.task.image : bootstrapImageBytes, inspectBootstrapImage;
import core.stdc.stdio : printf;

alias Worker = extern (C) void* function(void*) @nogc nothrow;
extern (C) int pthread_create(ulong*, const(void)*, Worker, void*) @nogc nothrow;
extern (C) int pthread_join(ulong, void**) @nogc nothrow;
__gshared SpinLock lock;
__gshared ulong counter;
void report(const(char)[] message) @nogc nothrow
{
    printf("%.*s\n", cast(int) message.length, message.ptr);
}

extern (C) void* worker(void*) @nogc nothrow
{
    for (uint i; i < 25000; ++i)
    {
        lock.lock();
        ++counter;
        lock.unlock();
    }
    return null;
}

extern (C) int main() @nogc nothrow
{
    uint failures = contracts(&report);
    ulong[4] threads;
    foreach (ref thread; threads)
        if (pthread_create(&thread, null, &worker, null))
            return 2;
    foreach (thread; threads)
        if (pthread_join(thread, null))
            return 2;
    if (counter != 100000)
    {
        report("FAIL concurrent spinlock");
        ++failures;
    }
    else
        report("PASS concurrent spinlock: 4 threads, 100000 increments");
    // Parser rejects malformed executable headers before dereferencing segment tables.
    ubyte[4096] image;
    auto h = cast(ElfHeader*) image.ptr;
    h.ident[0] = 0x7f;
    h.ident[1] = 'E';
    h.ident[2] = 'L';
    h.ident[3] = 'F';
    h.ident[4] = 2;
    h.ident[5] = 1;
    h.ident[6] = 1;
    h.type = 2;
    h.machine = elfMachine;
    h.version_ = 1;
    h.headerSize = 64;
    h.programSize = 56;
    h.programOffset = 64;
    h.programCount = 1;
    h.entry = 0x2000000;
    auto ph = cast(ProgramHeader*)(image.ptr + 64);
    *ph = ProgramHeader(1, 5, 0, 0x2000000, 0x2000000, 4096, 4096, 4096);
    ElfPlan plan;
    if (inspectElf(image[], plan) != Result.ok)
        ++failures;
    if (inspectBootstrapImage(image[], h.entry, plan) != Result.ok
            || inspectBootstrapImage(image[], h.entry - 4096, plan) != Result.ok
            || inspectBootstrapImage(image[], h.entry + 4096, plan) != Result.unsupported)
        ++failures;
    h.programCount = 3;
    ph[1] = ProgramHeader(1, 4, 0, h.entry + 4096, h.entry + 4096, 4096, 4096, 4096);
    ph[2] = ProgramHeader(1, 6, 0, h.entry + 8192, h.entry + 8192, 64, 8192, 4096);
    if (inspectBootstrapImage(image[], h.entry, plan) != Result.ok || plan.count != 3)
        ++failures;
    ph[2].virtual_ = ph[2].physical = h.entry + bootstrapImageBytes;
    if (inspectBootstrapImage(image[], h.entry, plan) != Result.unsupported)
        ++failures;
    h.programCount = 1;
    ph.flags = 6;
    if (inspectBootstrapImage(image[], h.entry, plan) == Result.ok)
        ++failures;
    ph.flags = 5;
    ph.memorySize = bootstrapImageBytes + 1;
    if (inspectBootstrapImage(image[], h.entry, plan) != Result.unsupported)
        ++failures;
    ph.memorySize = 4096;
    ph.fileSize = 4097;
    if (inspectElf(image[], plan) != Result.invalid)
        ++failures;
    ph.fileSize = 4096;
    ph.flags = 7;
    if (inspectElf(image[], plan) != Result.invalid)
        ++failures;
    ph.flags = 5;
    h.entry = 0x3000000;
    if (inspectElf(image[], plan) != Result.invalid)
        ++failures;
    h.entry = 0x2000000;
    h.programOffset = ulong.max;
    if (inspectElf(image[], plan) != Result.invalid)
        ++failures;
    report("ELF malformed-input checks finished");
    printf("HOST TESTS: %u failures\n", failures);
    return failures ? 1 : 0;
}
