module arch.loongarch64.uefi_input;

import boot.uefi.protocol : Key, Status, success, notReady;
import core.volatile : volatileLoad;

/** The reference firmware exposes its debug UART without reliably attaching
 * it to ConIn. Poll the same 16550 UART only when EFI reports no queued key.
 * This fallback is restricted to the QEMU virt reference board.
 */
Status pollSerialKey(out Key key) @nogc nothrow
{
    auto uart = cast(ubyte*) 0x1fe001e0;
    if ((volatileLoad(uart + 5) & 1) == 0)
        return notReady;
    auto character = volatileLoad(uart);
    if (character == 27)
        key.scan = 23;
    else
        key.unicode = character == '\n' ? '\r' : cast(wchar) character;
    return success;
}
