"""Minimal QMP client and pixel checks for the firmware/kernel display handoff.

Only the Python standard library is required. Screenshots come from QEMU's
emulated display, independently of the guest's serial assertions and readback.
"""
import json
from pathlib import Path
import socket
import struct
import time
import zlib
from font_bitmap import FONT_ATLAS


class DisplayProbe:
    def __init__(self, address, process):
        self.capture_path = Path(address).with_name('capture.ppm')
        self.connection = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.connection.settimeout(15)
        deadline = time.monotonic() + 5
        while True:
            try:
                self.connection.connect(str(address))
                break
            except (FileNotFoundError, ConnectionRefusedError):
                if process.poll() is not None or time.monotonic() >= deadline:
                    self.connection.close()
                    raise RuntimeError("QEMU did not open its QMP socket")
                time.sleep(0.05)
        self.stream = self.connection.makefile("rwb", buffering=0)
        greeting = json.loads(self.stream.readline())
        if "QMP" not in greeting:
            self.close()
            raise RuntimeError("Invalid QMP greeting")
        self.execute("qmp_capabilities")

    def execute(self, command, arguments=None):
        request = {"execute": command}
        if arguments is not None:
            request["arguments"] = arguments
        self.stream.write(json.dumps(request).encode() + b"\n")
        while True:
            try:
                line = self.stream.readline()
            except TimeoutError as error:
                raise RuntimeError(f"QMP {command} timed out") from error
            if not line:
                raise RuntimeError("QEMU disconnected during " + command)
            response = json.loads(line)
            # STOP, RESUME and other asynchronous events may precede the reply.
            if "error" in response:
                raise RuntimeError(f"QMP {command}: {response['error']}")
            if "return" in response:
                return response["return"]

    def capture(self, output, stage, uname_machine=None):
        """Pause for a consistent capture; always resume, even on failed checks."""
        # The serial GOP marker is sent just before painting the menu. Retry
        # briefly if QMP catches that paint in progress, within its 3s timeout.
        attempts = 10 if stage != "kernel" else 1
        for attempt in range(attempts):
            if stage != "kernel":
                time.sleep(0.05)
            running = self.execute("query-status")["running"]
            if running:
                self.execute("stop")
            try:
                self.execute("screendump", {"filename": str(self.capture_path)})
                width, height, pixels = read_ppm(self.capture_path)
                verify_pixels(width, height, pixels, stage, uname_machine)
                write_png(output, width, height, pixels)
                return
            except ValueError:
                if attempt + 1 == attempts:
                    raise
            finally:
                if running:
                    self.execute("cont")

    def send_key(self, code):
        self.execute("send-key", {
            "keys": [{"type": "qcode", "data": code}], "hold-time": 50,
        })
        # Firmware polls input on a timer; let a press/release complete before
        # sending the next key, so Return and the following menu choice differ.
        time.sleep(0.1)

    def close(self):
        self.stream.close()
        self.connection.close()


def read_ppm(path):
    with path.open("rb") as stream:
        if stream.readline().strip() != b"P6":
            raise ValueError("Unexpected QEMU screenshot format")
        dimensions = stream.readline()
        while dimensions.startswith(b"#"):
            dimensions = stream.readline()
        width, height = map(int, dimensions.split())
        if stream.readline().strip() != b"255":
            raise ValueError("Unexpected QEMU screenshot color depth")
        pixels = stream.read()
    if len(pixels) != width * height * 3:
        raise ValueError("Truncated QEMU screenshot")
    return width, height, pixels


def verify_pixels(width, height, pixels, stage, uname_machine=None):
    if width < 800 or height < 600:
        raise ValueError(f"{stage}: unexpected display size {width}x{height}")
    samples = [(0, 0, 0x38B6A4), (0, 12, 0x101820)]
    if stage == "menu":
        samples += [(50, 150, 0x244354)]
        title, color = 'D-L4 Native Microkernel', 0xF1F5F9
    elif stage == "kernel":
        samples += [(50, 150, 0x101820)]
        title, color = 'D-L4 Kernel', 0xFFFFFF
    elif stage == "memory-map":
        samples += [(50, 150, 0x101820)]
        title, color = 'Firmware memory map', 0xFFFFFF
    else:
        raise ValueError("Unknown display stage " + stage)
    for x, y, expected in samples:
        offset = (y * width + x) * 3
        actual = int.from_bytes(pixels[offset:offset + 3], "big")
        if actual != expected:
            raise ValueError(
                f"{stage}: pixel ({x},{y})={actual:06x}, expected {expected:06x}")
    # Verify every ink and background pixel of mixed-case text against the
    # generated Sarasa atlas, independently of the guest's VRAM assertions.
    atlas = json.loads(FONT_ATLAS.read_text())
    def text_matches(value, x, y, scale, foreground):
        for index, character in enumerate(value):
            for row, bits in enumerate(atlas['rows'][ord(character) - 32]):
                for column in range(8):
                    expected = foreground if bits & (1 << (7 - column)) else 0x101820
                    for sy in range(scale):
                        for sx in range(scale):
                            px = x + (index * 8 + column) * scale + sx
                            py = y + row * scale + sy
                            offset = (py * width + px) * 3
                            if int.from_bytes(pixels[offset:offset + 3], 'big') != expected:
                                raise ValueError(f'{stage}: Sarasa glyph {character!r} at ({px},{py})')
    text_matches(title, 48, 48, 3, color)
    if stage == 'kernel':
        text_matches('Sarasa Mono SC: Aa Bb Cc Xx Yy Zz 0123456789',
                     48, 420, 2, 0xD5E3EB)
        if uname_machine is not None:
            text_matches('$ uname -a', 48, 548, 2, 0xD5E3EB)
            identity = 'L4-Core l4-core 0.1.0-dev SMP BetterC ' + uname_machine
            for row, start in enumerate(range(0, len(identity), 58)):
                text_matches(identity[start:start + 58], 48, 584 + row * 36, 2, 0xD5E3EB)


def write_png(path, width, height, pixels):
    """Encode RGB scanlines without adding an image-library dependency."""
    def chunk(kind, data):
        return (struct.pack(">I", len(data)) + kind + data
                + struct.pack(">I", zlib.crc32(kind + data)))

    stride = width * 3
    scanlines = b"".join(b"\0" + pixels[row:row + stride]
                         for row in range(0, len(pixels), stride))
    header = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    Path(path).write_bytes(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header)
                           + chunk(b"IDAT", zlib.compress(scanlines))
                           + chunk(b"IEND", b""))
