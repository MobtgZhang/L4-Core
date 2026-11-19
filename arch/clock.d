module arch.clock;

/**
 * Monotonic counter for the selected QEMU reference board.
 *
 * initializeClock runs once on the boot CPU, before AP startup. All callers
 * subsequently read immutable frequency data. CPU instructions, clock rates
 * and PIT calibration stay here rather than leaking into kernel policy.
 */
private __gshared ulong frequency;

version (X86_64)
{
    import arch.io : port_in32;

    extern (C) @nogc nothrow
    {
        ulong timestamp();
        ubyte port_in(ushort port);
        void port_out(ushort port, ubyte value);
    }

    ulong readCounter() @nogc nothrow
    {
        return timestamp();
    }

    bool initializeClock() @nogc nothrow
    {
        // Calibrate TSC against PIT channel 2 (1,193,182 Hz). This does not
        // disturb channel 0, which is reserved for scheduler interrupts.
        ubyte saved = port_in(0x61);
        port_out(0x61, cast(ubyte)(saved & ~3U));
        port_out(0x43, 0xb0); // Channel 2, low/high byte, mode 0, binary.
        port_out(0x42, 0xff);
        port_out(0x42, 0xff);
        ulong started = readCounter();
        port_out(0x61, cast(ubyte)((saved & ~2U) | 1));
        uint polls;
        while ((port_in(0x61) & 0x20) == 0)
        {
            if (++polls == 100_000_000)
            {
                port_out(0x61, saved);
                return false;
            }
        }
        ulong elapsed = readCounter() - started;
        port_out(0x61, saved);
        if (elapsed == 0 || elapsed > ulong.max / 1_193_182)
            return false;
        frequency = elapsed * 1_193_182 / 65_535;
        return frequency >= 100;
    }
}
else version (AArch64)
{
    extern (C) ulong a64_time() @nogc nothrow;
    extern (C) ulong a64_frequency() @nogc nothrow;
    alias readCounter = a64_time;
    bool initializeClock() @nogc nothrow
    {
        frequency = a64_frequency();
        return frequency >= 100;
    }
}
else version (RISCV64)
{
    extern (C) ulong riscv_time() @nogc nothrow;
    alias readCounter = riscv_time;
    bool initializeClock() @nogc nothrow
    {
        // QEMU virt timebase-frequency. General boards must obtain this value
        // from firmware; riscv_timer currently targets the same 10 MHz clock.
        frequency = 10_000_000;
        return true;
    }
}
else version (LoongArch64)
{
    extern (C) ulong la_time() @nogc nothrow;
    extern (C) ulong la_frequency() @nogc nothrow;
    alias readCounter = la_time;
    bool initializeClock() @nogc nothrow
    {
        frequency = la_frequency();
        return frequency >= 100;
    }
}

ulong counterFrequency() @nogc nothrow
{
    return frequency;
}
