module boot.uefi.graphics;

import abi.bootinfo;
import abi.native;
import boot.uefi.protocol;
import drivers.video.framebuffer;

/** GOP is owned by firmware only until ExitBootServices. No GOP pointer is
 * placed in BootInfo: the handoff contains just the physical pixel buffer and
 * its layout. Kernel display drivers must establish their own device access.
 */
struct GopMenu
{
    private Graphics* protocol;
    private ulong framebufferAddress, framebufferBytes;
    private uint pixelFormat;
    Framebuffer screen;

    Result initialize(SystemTable* system) @nogc nothrow
    {
        this = GopMenu.init;
        auto guid = gopGuid;
        auto status = call(system.boot.f[BootService.locateProtocol], cast(ulong)&guid, 0, cast(ulong)&protocol);
        if (status != success || protocol is null || protocol.mode is null)
            return Result.notFound;

        uint selected = uint.max;
        // QueryMode returns a caller-owned allocation. Free each result immediately;
        // do not retain its pointer across SetMode or the final memory map.
        foreach (mode; 0 .. protocol.mode.maxMode < 128 ? protocol.mode.maxMode : 128)
        {
            ulong bytes;
            GraphicsInfo* information;
            status = call(protocol.query, cast(ulong) protocol, mode,
                    cast(ulong)&bytes, cast(ulong)&information);
            if (status != success)
                continue;
            if (information !is null && bytes >= GraphicsInfo.sizeof
                    && information.pixelFormat <= 1 && information.width >= 800
                    && information.height >= 600)
            {
                if (selected == uint.max)
                    selected = mode;
                if (information.width == 1024 && information.height == 768)
                    selected = mode;
            }
            bool preferred = information !is null && bytes >= GraphicsInfo.sizeof
                && information.width == 1024 && information.height == 768
                && information.pixelFormat <= 1;
            if (information !is null)
                call(system.boot.f[BootService.freePool], cast(ulong) information);
            if (preferred)
                break;
        }
        if (selected == uint.max)
            return Result.unsupported;
        status = call(protocol.setMode, cast(ulong) protocol, selected);
        if (status != success || protocol.mode.info is null
                || protocol.mode.infoSize < GraphicsInfo.sizeof)
            return Result.io;
        auto mode = protocol.mode;
        auto result = screen.attach(mode.framebuffer, mode.framebufferSize,
                mode.info.width, mode.info.height,
                mode.info.stride, mode.info.pixelFormat);
        if (result == Result.ok)
        {
            framebufferAddress = mode.framebuffer;
            framebufferBytes = mode.framebufferSize;
            pixelFormat = mode.info.pixelFormat;
        }
        return result;
    }

    void draw() @nogc nothrow
    {
        if (!screen.ready())
            return;
        screen.clear(0x101820);
        screen.rectangle(0, 0, screen.width, 8, 0x38b6a4);
        screen.text(48, 48, "D-L4 Native Microkernel", 0xf1f5f9, 3);
        screen.text(48, 108, "UEFI Graphics Output Protocol", 0x8ba5b7);
        screen.rectangle(48, 144, screen.width - 96, 58, 0x244354);
        screen.text(68, 165, "1. Boot system (EXT4 root)", 0xffffff);
        screen.text(68, 233, "2. Boot with diagnostics", 0xd5e3eb);
        screen.text(68, 301, "3. Firmware memory map", 0xd5e3eb);
        screen.text(68, 369, "4. Return to firmware", 0xd5e3eb);
        screen.text(48, screen.height - 96, "Press 1-4 or Enter. Default: boot in 3 seconds.", 0x8ba5b7);
        screen.text(48, screen.height - 60, "Firmware GOP -> ExitBootServices -> Native VGA", 0x38b6a4);
    }

    void handoff(BootInfo* information) @nogc nothrow
    {
        if (information is null || !screen.ready())
            return;
        // Publish the validated value snapshot; BootInfo never retains a
        // pointer into GOP's firmware-owned mode structures.
        information.framebuffer = framebufferAddress;
        information.framebufferSize = framebufferBytes;
        information.width = screen.width;
        information.height = screen.height;
        information.pixelsPerLine = screen.stride;
        information.pixelFormat = pixelFormat;
    }

    /// A compact firmware-map view uses the same GOP surface as the menu.
    /// Descriptor stride belongs to firmware and can exceed our struct size.
    void showMemoryMap(const(ubyte)[] descriptors, ulong stride) @nogc nothrow
    {
        if (!screen.ready() || stride < Descriptor.sizeof || descriptors.length % stride)
            return;
        screen.clear(0x101820);
        screen.rectangle(0, 0, screen.width, 8, 0x38b6a4);
        screen.text(48, 48, "Firmware memory map", 0xffffff, 3);
        screen.text(48, 112, "Physical address     Pages                UEFI type", 0x38b6a4);
        uint row = 152;
        for (ulong offset; offset < descriptors.length && row + 32 < screen.height - 96;
                offset += stride, row += 32)
        {
            auto descriptor = cast(const(Descriptor)*)(descriptors.ptr + offset);
            drawHex(48, row, descriptor.physical);
            drawHex(340, row, descriptor.pages);
            drawHex(632, row, descriptor.type);
        }
        screen.text(48, screen.height - 96, "First entries shown. Full map: serial console.", 0x8ba5b7);
        screen.text(48, screen.height - 60, "Press any key to return to the boot menu.", 0x38b6a4);
    }

    private void drawHex(uint x, uint y, ulong value) @nogc nothrow
    {
        char[16] digits;
        foreach (index; 0 .. digits.length)
            digits[15 - index] = "0123456789ABCDEF"[(value >> (index * 4)) & 15];
        screen.text(x, y, digits[], 0xd5e3eb);
    }
}
