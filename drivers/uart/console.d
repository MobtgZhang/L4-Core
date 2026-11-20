module drivers.uart.console;
import abi.native;

extern (C) void uart_putc(ubyte c) @nogc nothrow;

/// Optional native-display mirror. Installed at boot; device writes run only
/// on the boot CPU, so the serial device and display share one writer.
alias ConsoleMirror = void function(const(ubyte)[]) @nogc nothrow;
__gshared ConsoleMirror consoleMirror;
void write(scope const(char)[] value) @nogc nothrow
{
    foreach (c; value)
    {
        if (c == '\n')
            uart_putc('\r');
        uart_putc(c);
    }
}

void line(const(char)[] value) @nogc nothrow
{
    write(value);
    write("\n");
}

void hex(ulong value) @nogc nothrow
{
    write("0x");
    for (int i = 15; i >= 0; --i)
        uart_putc("0123456789abcdef"[(value >> (i * 4)) & 15]);
}

Result deviceWrite(ulong context, ulong offset, const(ubyte)[] data, out size_t count) @nogc nothrow
{
    count = 0;
    if (offset)
        return Result.invalid;
    if (consoleMirror !is null)
        consoleMirror(data);
    foreach (c; data)
    {
        uart_putc(c);
        ++count;
    }
    return Result.ok;
}
