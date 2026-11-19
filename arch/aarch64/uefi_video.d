module arch.aarch64.uefi_video;

import abi.native;
import boot.uefi.protocol;
import drivers.video.vga;

/**
 * AAVMF ships VirtioGpuDxe/RamfbDxe, but no QemuVideoDxe for Standard VGA.
 * Supply a small GOP for that board/device combination. Other firmwares keep
 * their own GOP. This provider is used only before ExitBootServices, and the
 * kernel subsequently programs the VGA independently.
 */
private __gshared SystemTable* firmware;
private __gshared VgaDisplay video;
private __gshared Graphics protocol;
private __gshared GraphicsMode mode;
private __gshared GraphicsInfo information;
private __gshared void* handle;

Result installVgaGop(SystemTable* system) @nogc nothrow
{
    auto result = video.initialize();
    if (result != Result.ok)
        return result;
    firmware = system;
    information.width = 1024;
    information.height = 768;
    information.pixelFormat = 1; // BGRX, matching the Standard VGA 32-bit mode.
    information.stride = 1024;
    mode.maxMode = 1;
    mode.info = &information;
    mode.infoSize = GraphicsInfo.sizeof;
    mode.framebuffer = video.physicalAddress;
    mode.framebufferSize = 1024 * 768 * 4;
    protocol = Graphics(cast(void*)&queryMode, cast(void*)&setMode,
            cast(void*)&blt, &mode);
    auto guid = gopGuid;
    auto status = call(system.boot.f[BootService.installProtocolInterface], cast(ulong)&handle,
            cast(ulong)&guid, 0, cast(ulong)&protocol);
    return status == success ? Result.ok : Result.io;
}

private extern (C) Status queryMode(Graphics* self, uint number,
        ulong* bytes, GraphicsInfo** output) @nogc nothrow
{
    if (self != &protocol || bytes is null || output is null)
        return invalidParameter;
    if (number != 0)
        return unsupported;
    *output = null;
    auto status = call(firmware.boot.f[BootService.allocatePool], 4, GraphicsInfo.sizeof, cast(ulong) output);
    if (status != success)
        return status;
    **output = information;
    *bytes = GraphicsInfo.sizeof;
    return success;
}

private extern (C) Status setMode(Graphics* self, uint number) @nogc nothrow
{
    if (self != &protocol)
        return invalidParameter;
    if (number != 0)
        return unsupported;
    if (video.initialize() != Result.ok)
        return deviceError;
    // UEFI requires a successful SetMode to clear the visible display.
    video.screen.clear(0);
    return success;
}

private bool videoRectangle(ulong x, ulong y, ulong width, ulong height) @nogc nothrow
{
    return width != 0 && height != 0 && x < information.width && y < information.height
        && width <= information.width - x && height <= information.height - y;
}

private extern (C) Status blt(Graphics* self, uint* buffer, uint operation,
        ulong sourceX, ulong sourceY, ulong destinationX,
        ulong destinationY, ulong width, ulong height,
        ulong delta) @nogc nothrow
{
    if (self != &protocol || operation > 3 || width == 0 || height == 0)
        return invalidParameter;
    if ((operation != 1 && !videoRectangle(destinationX, destinationY, width, height))
            || ((operation == 1 || operation == 3) && !videoRectangle(sourceX, sourceY, width, height)))
        return invalidParameter;
    if (operation == 0)
    {
        if (buffer is null)
            return invalidParameter;
        video.screen.rectangle(cast(uint) destinationX, cast(uint) destinationY,
                cast(uint) width, cast(uint) height, *buffer);
        return success;
    }
    ulong bufferX = operation == 1 ? destinationX : sourceX;
    ulong bufferY = operation == 1 ? destinationY : sourceY;
    if (operation != 3)
    {
        if (buffer is null || width > ulong.max / 4)
            return invalidParameter;
        if (delta == 0)
            delta = width * 4;
        if ((delta & 3) != 0 || bufferX > delta / 4 || width > delta / 4 - bufferX
                || bufferY > ulong.max - height || bufferY + height > ulong.max / delta)
            return invalidParameter;
    }
    foreach (row; 0 .. height)
    {
        // Video-to-video copies have memmove semantics, including overlap.
        ulong y = operation == 3 && destinationY > sourceY ? height - 1 - row : row;
        foreach (column; 0 .. width)
        {
            ulong x = operation == 3 && destinationY == sourceY && destinationX > sourceX
                ? width - 1 - column : column;
            uint color;
            if (operation == 1 || operation == 3)
                color = video.screen.pixel(cast(uint)(sourceX + x), cast(uint)(sourceY + y));
            if (operation == 1)
                buffer[(bufferY + y) * (delta / 4) + bufferX + x] = color;
            else
            {
                if (operation == 2)
                    color = buffer[(bufferY + y) * (delta / 4) + bufferX + x];
                video.screen.rectangle(cast(uint)(destinationX + x), cast(uint)(destinationY + y), 1, 1, color);
            }
        }
    }
    return success;
}
