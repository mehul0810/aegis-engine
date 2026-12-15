"""Small, original RGBA fixtures for the macOS checkpoint reader."""
from pathlib import Path
import struct
import subprocess
import tempfile
import zlib


def png(red, level=6):
    def chunk(kind, data):
        return (struct.pack(">I", len(data)) + kind + data
                + struct.pack(">I", zlib.crc32(kind + data)))

    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 2, 1, 8, 6, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(bytes([0, 1, 2, 3, 255, red, 0, 0, 255]), level))
            + chunk(b"IEND", b""))


with tempfile.TemporaryDirectory() as folder:
    root = Path(folder)
    tool = root / "compare"
    subprocess.run(["swiftc", Path(__file__).with_name("compare-route-png.swift"), "-o", tool], check=True)
    first, second = root / "first", root / "second"
    first.mkdir()
    second.mkdir()
    name = "view.png"
    image = second / name
    (first / name).write_bytes(png(17))

    def check(expected, *names, width=2, target=second):
        result = subprocess.run([tool, str(width), "1", first, target, *names],
                                capture_output=True, text=True, timeout=15)
        if result.returncode != int(bool(expected)) or expected not in result.stderr:
            raise RuntimeError((result.returncode, result.stdout, result.stderr))

    check("cannot open", name)
    image.write_bytes(png(17, 0))
    check("", name)
    check("reused", name, target=first)
    check("unique", name, name)
    check("unique", "../view.png")
    check("usage", name, width=4097)
    check("invalid", name, width=1)
    image.write_bytes(png(18))
    check("changed at x=1 row=0 RGBA channel=0", name)
    encoded = png(17)
    image.write_bytes(encoded[:encoded.index(b"IDAT") + 6])
    check("invalid", name)
    damaged = bytearray(encoded)
    damaged[encoded.index(b"IDAT") + 5] ^= 1
    image.write_bytes(damaged)
    check("invalid", name)
    image.write_bytes(b"broken")
    check("invalid", name)
    image.unlink()
    image.symlink_to(first / name)
    check("cannot open", name)
    image.unlink()
    image.write_bytes(png(17))
    check("", name)
    print("PNG comparison, controls and recovery passed")
