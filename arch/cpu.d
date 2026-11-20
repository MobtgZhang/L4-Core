module arch.cpu;

/// Architecture-owned spin-loop hint. No firmware or scheduler dependencies.
extern (C) void cpu_relax() @nogc nothrow;
