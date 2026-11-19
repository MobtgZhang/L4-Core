module drivers.video.framebuffer;

import abi.native;
import drivers.video.font : glyph, glyphWidth, glyphHeight;
import core.volatile : volatileLoad, volatileStore;

/**
 * Checked 32-bit linear framebuffer shared by UEFI drawing and native drivers.
 * Colors at this interface are 0x00RRGGBB. Pixel format 0 stores RGB bytes;
 * format 1 stores BGR bytes, matching UEFI GOP's two linear formats.
 * The owner supplies a mapped MMIO range and serializes all drawing operations.
 */
struct Framebuffer
{
    private uint* pixels;
    uint width, height, stride;
    private uint format;

    Result attach(ulong address, ulong bytes, uint columns, uint rows,
            uint pixelsPerRow, uint pixelFormat) @nogc nothrow
    {
        this = Framebuffer.init;
        ulong required = cast(ulong) pixelsPerRow * rows * 4;
        if (address == 0 || (address & 3) != 0 || columns == 0 || rows == 0
                || columns > pixelsPerRow || pixelFormat > 1 || required > bytes
                || bytes > ulong.max - address || pixelsPerRow > 16_384 || rows > 16_384)
            return Result.invalid;
        pixels = cast(uint*) address;
        width = columns;
        height = rows;
        stride = pixelsPerRow;
        format = pixelFormat;
        return Result.ok;
    }

    bool ready() const @nogc nothrow
    {
        return pixels !is null;
    }

    private uint encoded(uint color) const @nogc nothrow
    {
        color &= 0xffffff;
        return format == 1 ? color : ((color & 0xff) << 16)
            | (color & 0xff00) | ((color >> 16) & 0xff);
    }

    void rectangle(uint x, uint y, uint columns, uint rows, uint color) @nogc nothrow
    {
        if (!ready() || x >= width || y >= height)
            return;
        if (columns > width - x)
            columns = width - x;
        if (rows > height - y)
            rows = height - y;
        uint value = encoded(color);
        foreach (row; 0 .. rows)
            foreach (column; 0 .. columns)
                volatileStore(pixels + cast(size_t)(y + row) * stride + x + column, value);
    }

    // MMIO reads may have device side effects, so this operation is not const.
    uint pixel(uint x, uint y) @nogc nothrow
    {
        if (!ready() || x >= width || y >= height)
            return 0;
        // Swapping red and blue is its own inverse.
        return encoded(volatileLoad(pixels + cast(size_t) y * stride + x));
    }

    void clear(uint color) @nogc nothrow
    {
        rectangle(0, 0, width, height, color);
    }

    void text(uint x, uint y, scope const(char)[] value, uint color, uint scale = 2) @nogc nothrow
    {
        if (!ready() || scale == 0 || scale > 4 || y >= height)
            return;
        uint origin = x;
        foreach (character; value)
        {
            if (character == '\n')
            {
                x = origin;
                if (height - y <= glyphHeight * scale)
                    return;
                y += glyphHeight * scale;
                continue;
            }
            if (x >= width || width - x < glyphWidth * scale)
                return;
            auto rows = glyph(character);
            foreach (row; 0 .. glyphHeight)
                foreach (column; 0 .. glyphWidth)
                    if (rows[row] & (1U << (glyphWidth - 1 - column)))
                        rectangle(x + column * scale, y + row * scale, scale, scale, color);
            x += glyphWidth * scale;
        }
    }
}
