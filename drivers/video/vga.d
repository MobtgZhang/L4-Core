module drivers.video.vga;

import abi.bootinfo;
import abi.native;
import arch.io : pciRead, pciWrite;
import drivers.pci.device;
import drivers.video.framebuffer;
import drivers.video.font : glyph;
import core.volatile : volatileLoad, volatileStore;

/**
 * Native driver for QEMU Standard VGA (1234:1111), using its PCI MMIO Bochs
 * display interface. This is actual mode programming after ExitBootServices;
 * no UEFI function or protocol pointer is used here.
 *
 * The register layout is a device property shared across CPU architectures.
 * PCI configuration access and board addressing remain behind arch.io.
 * The kernel retains the framebuffer mapping before per-task MMU replacement.
 * Console writes are serialized on the boot CPU.
 */
struct VgaDisplay
{
    private enum ushort idRegister = 0;
    private enum ushort xResolution = 1;
    private enum ushort yResolution = 2;
    private enum ushort bitsPerPixel = 3;
    private enum ushort enable = 4;
    private enum ushort virtualWidth = 6;
    private enum ushort xOffset = 8;
    private enum ushort yOffset = 9;
    private enum ushort linearFramebufferEnabled = 0x41;
    // BAR2 remaps VGA ports 0x3c0..0x3df at +0x400 on every CPU.
    // These offsets describe the device, not the CPU's port-I/O mechanism.
    private enum uint legacyWindow = 0x400;
    private enum uint dispiWindow = 0x500;
    private enum uint miscellaneousWrite = 0x02;
    private enum uint miscellaneousRead = 0x0c;
    private enum uint colorInputStatus = 0x1a;
    private enum ubyte displayEnabled = 0x20;
    private ushort* registers;
    Framebuffer screen;
    ulong physicalAddress;
    private uint consoleColumn, consoleRow;
    private enum uint consoleColumns = 58;
    private enum uint consoleRows = 5;
    private char[consoleColumns][consoleRows] consoleLines;

    /// A small native console below the boot diagnostics. Keep the last five
    /// lines, wrap at glyph boundaries, and support form-feed to clear the view.
    void writeConsole(const(ubyte)[] bytes) @nogc nothrow
    {
        if (!screen.ready())
            return;
        foreach (character; bytes)
        {
            if (character == '\f')
            {
                foreach (ref row; consoleLines)
                    row[] = 0;
                consoleColumn = consoleRow = 0;
                continue;
            }
            if (character == '\r')
            {
                consoleColumn = 0;
                continue;
            }
            if (character != '\n' && (character < 32 || character > 126))
                continue;
            if (character == '\n' || consoleColumn == consoleColumns)
            {
                consoleColumn = 0;
                if (++consoleRow == consoleRows)
                {
                    foreach (i; 1 .. consoleRows)
                        consoleLines[i - 1] = consoleLines[i];
                    consoleLines[consoleRows - 1][] = 0;
                    --consoleRow;
                }
                if (character == '\n')
                    continue;
            }
            consoleLines[consoleRow][consoleColumn++] = cast(char) character;
        }
        screen.rectangle(48, 548, 928, 192, 0x101820);
        foreach (i, ref row; consoleLines)
        {
            size_t length;
            while (length < row.length && row[length])
                ++length;
            screen.text(48, 548 + cast(uint) i * 36, row[0 .. length], 0xd5e3eb);
        }
    }

    private void set(ushort index, ushort value) @nogc nothrow
    {
        volatileStore(registers + index, value);
    }

    Result initialize(const BootInfo* boot = null) @nogc nothrow
    {
        this = VgaDisplay.init;
        foreach (functionId; 0 .. 256U)
        {
            if (pciRead(functionId, 0) != 0x11111234)
                continue;
            PciDevice device = PciDevice(functionId);
            ulong pixels = device.memoryBar(0);
            ulong control = device.memoryBar(2);
            if (pixels == 0 || control == 0 || (control & 1) != 0
                    || control > ulong.max - 4096)
                return Result.invalid;
            // Command only: never echo PCI Status write-one-to-clear bits.
            pciWrite(functionId, 4, (device.read(4) & 0xffff) | 2);
            registers = cast(ushort*)(control + dispiWindow);
            ushort identity = volatileLoad(registers + idRegister);
            if (identity < 0xb0c0 || identity > 0xb0c5)
                return Result.unsupported;
            // Confirm the selected device is the display handed off by GOP.
            // Firmware may report a smaller active range than the full VGA BAR.
            if (boot !is null && (boot.framebuffer != pixels || boot.framebufferSize < 1024 * 768 * 4))
                return Result.denied;
            set(enable, 0);
            set(xResolution, 1024);
            set(yResolution, 768);
            set(bitsPerPixel, 32);
            set(virtualWidth, 1024);
            set(xOffset, 0);
            set(yOffset, 0);
            set(enable, linearFramebufferEnabled);
            // DISPI mode registers do not unblank VGA's attribute controller.
            // AAVMF does not initialize Standard VGA, so explicitly select the
            // color status register, reset the index/data flip-flop, and set
            // Palette Address Source bit 5 to enable display scanout.
            auto legacy = cast(ubyte*)(control + legacyWindow);
            volatileStore(legacy + miscellaneousWrite,
                    cast(ubyte)(volatileLoad(legacy + miscellaneousRead) | 1));
            volatileLoad(legacy + colorInputStatus);
            volatileStore(legacy, displayEnabled);
            volatileLoad(legacy + colorInputStatus);
            if (volatileLoad(registers + xResolution) != 1024
                    || volatileLoad(registers + yResolution) != 768
                    || volatileLoad(registers + bitsPerPixel) != 32
                    || (volatileLoad(registers + enable) & linearFramebufferEnabled) != linearFramebufferEnabled
                    || (volatileLoad(legacy) & displayEnabled) == 0)
                return Result.io;
            // Standard VGA's 32-bit mode is little-endian BGRX.
            physicalAddress = pixels;
            return screen.attach(pixels, 1024 * 768 * 4, 1024, 768, 1024, 1);
        }
        return Result.notFound;
    }

    Result showBoot() @nogc nothrow
    {
        if (!screen.ready())
            return Result.invalid;
        screen.clear(0x101820);
        screen.rectangle(0, 0, screen.width, 8, 0x38b6a4);
        screen.text(48, 48, "D-L4 Kernel", 0xffffff, 3);
        screen.text(48, 108, "Native VGA driver active", 0x38b6a4);
        screen.text(48, 156, "UEFI Boot Services have exited", 0x8ba5b7);
        screen.text(48, 228, "Initializing memory, storage and SMP", 0xd5e3eb);
        screen.text(48, 276, "Starting isolated D user tasks", 0xd5e3eb);
        screen.text(48, 356, "Detailed test results: serial console", 0x8ba5b7);
        screen.text(48, 420, "Sarasa Mono SC: Aa Bb Cc Xx Yy Zz 0123456789", 0xd5e3eb);
        screen.text(48, 468, "Default root filesystem: EXT4", 0x38b6a4);
        // Read back VRAM as well as mode registers: successful programming
        // alone does not prove that the framebuffer is accessible to the CPU.
        auto letter = glyph('D');
        bool ink;
        foreach (row; 0 .. letter.length)
            foreach (column; 0 .. 8U)
                if (letter[row] & (1U << (7 - column)))
                    ink = ink || screen.pixel(48 + column * 3, 48 + cast(uint) row * 3) == 0xffffff;
        return screen.pixel(0, 0) == 0x38b6a4
            && screen.pixel(0, 12) == 0x101820
            && ink ? Result.ok : Result.io;
    }
}
