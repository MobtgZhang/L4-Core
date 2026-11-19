module tests.video;

import abi.native : Result;
import drivers.video.framebuffer : Framebuffer;
import drivers.video.font : glyph, glyphWidth, glyphHeight;

alias VideoReport = void function(const(char)[]) @nogc nothrow;

/// Guard words and row padding detect writes outside the visible pixel range.
uint videoContracts(VideoReport report) @nogc nothrow
{
    uint failures;
    void check(bool condition, const(char)[] message) @nogc nothrow
    {
        if (!condition)
        {
            ++failures;
            report(message);
        }
    }

    uint[66] memory;
    memory[] = 0xdeadbeef;
    ulong address = cast(ulong)(memory.ptr + 1);
    Framebuffer screen;
    check(screen.attach(address, 256, 6, 8, 8, 1) == Result.ok,
            "FAIL framebuffer BGR attach");
    screen.clear(0x123456);
    check(memory[0] == 0xdeadbeef && memory[65] == 0xdeadbeef,
            "FAIL framebuffer clear guard words");
    foreach (row; 0 .. 8)
        check(memory[1 + row * 8 + 6] == 0xdeadbeef
                && memory[1 + row * 8 + 7] == 0xdeadbeef,
                "FAIL framebuffer stride padding");
    check(memory[1] == 0x123456 && screen.pixel(5, 7) == 0x123456,
            "FAIL framebuffer BGR encoding");
    screen.rectangle(5, 7, uint.max, uint.max, 0xabcdef);
    screen.rectangle(uint.max, uint.max, 10, 10, 0);
    check(screen.pixel(5, 7) == 0xabcdef && screen.pixel(4, 7) == 0x123456
            && memory[65] == 0xdeadbeef,
            "FAIL framebuffer rectangle clipping");
    check(screen.pixel(6, 7) == 0 && screen.pixel(0, 8) == 0,
            "FAIL framebuffer read clipping");

    check(screen.attach(address, 256, 6, 8, 8, 0) == Result.ok,
            "FAIL framebuffer RGB attach");
    screen.clear(0x123456);
    check(memory[1] == 0x563412 && screen.pixel(0, 0) == 0x123456,
            "FAIL framebuffer RGB encoding");
    // A complete atlas comparison verifies lowercase ink, baseline and clipping.
    uint[20 * glyphHeight + 2] letters;
    letters[] = 0xdeadbeef;
    Framebuffer text;
    check(text.attach(cast(ulong)(letters.ptr + 1), (letters.length - 2) * 4,
                16, glyphHeight, 20, 1) == Result.ok, "FAIL font surface attach");
    text.clear(0);
    text.text(0, 0, "Aa", 0xffffff, 1);
    check(glyph('A') != glyph('a') && glyph('B') != glyph('b')
            && glyph('X') != glyph('x'), "FAIL Sarasa case distinction");
    foreach (index, character; "Aa")
    {
        auto bitmap = glyph(character);
        foreach (row; 0 .. glyphHeight)
            foreach (column; 0 .. glyphWidth)
                check(text.pixel(cast(uint) index * glyphWidth + column, row)
                        == ((bitmap[row] & (1U << (7 - column))) ? 0xffffff : 0),
                        "FAIL Sarasa uppercase/lowercase rendering");
    }
    text.text(8, glyphHeight - 1, "g", 0xffffff, 4);
    check(letters[0] == 0xdeadbeef && letters[$ - 1] == 0xdeadbeef,
            "FAIL font bottom clipping guards");
    check(glyph(cast(char) 0xff) == glyph('?'), "FAIL font fallback");

    check(screen.attach(address, 191, 6, 8, 8, 0) == Result.invalid && !screen.ready(),
            "FAIL framebuffer short mapping");
    check(screen.attach(address + 1, 256, 6, 8, 8, 0) == Result.invalid,
            "FAIL framebuffer misaligned mapping");
    check(screen.attach(address, 256, 9, 8, 8, 0) == Result.invalid,
            "FAIL framebuffer invalid stride");
    check(screen.attach(address, 256, 6, 8, 8, 2) == Result.invalid,
            "FAIL framebuffer unsupported GOP format");
    check(screen.attach(ulong.max - 3, 256, 6, 8, 8, 0) == Result.invalid,
            "FAIL framebuffer address overflow");
    screen.clear(0);
    screen.text(0, 0, "INVALID MAPPING", 0xffffff);
    check(memory[0] == 0xdeadbeef && memory[65] == 0xdeadbeef,
            "FAIL framebuffer detached writes");
    if (failures == 0)
        report("PASS framebuffer encoding clipping stride and glyph contracts");
    return failures;
}
