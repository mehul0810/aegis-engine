"""Exercise the shipping CLI with private temporary synthetic PNG fixtures."""
import shutil
import struct
import subprocess
import tempfile
import unittest
import zlib
from pathlib import Path


def chunk(tag, payload):
    return (struct.pack(">I", len(payload)) + tag + payload +
            struct.pack(">I", zlib.crc32(tag + payload)))


def fixture(width=512, height=512, alpha=None, keyed=False):
    # L-shaped edge, off-axis red mark. No external art or image dependencies.
    header = struct.pack(">IIBBBBB", width, height, 8, 2 if alpha is None else 6, 0, 0, 0)
    out = bytearray(b"\x89PNG\r\n\x1a\n") + chunk(b"IHDR", header)
    if keyed:
        out.extend(chunk(b"tRNS", bytes(6)))
    channel = b"" if alpha is None else b"\xff"
    black, white = bytes(3) + channel, b"\xff"*3 + channel
    rows = bytearray()
    for y in range(height):
        a = black if y < 319 else white
        if 14 <= y < 45:
            a = b"\xff\x00\x00" + channel
        rows.extend(b"\0" + a*127 + white*(width-127))
    if alpha is not None:
        rows[4] = alpha
    return out + chunk(b"IDAT", zlib.compress(rows, 1)) + chunk(b"IEND", b"")


@unittest.skipUnless(shutil.which("xcrun"), "Requires the macOS Swift toolchain")
class SurfaceCookTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        temp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(temp.cleanup)
        cls.dir = Path(temp.name)
        cls.tool = cls.dir / "cook-surface"
        subprocess.run(["swiftc", "-O", Path(__file__).with_name("cook-surface.swift"),
                        "-o", cls.tool], check=True)

    def invoke(self, mode, data, dest, ok=True):
        source = self.dir / "tile.png"
        source.write_bytes(data)
        process = subprocess.run([self.tool, source, mode, dest], capture_output=True)
        self.assertEqual(process.returncode, 0 if ok else 1, process.stderr)

    def test_aligned_channels_repeat_and_wrapping(self):
        data = fixture()
        dst = self.dir / "map.rgba"
        self.invoke("pigment", data, dst)
        pigment = dst.read_bytes()
        self.assertEqual(len(pigment), 1024*1024*4)
        red = (52*1024 + 70)*4
        self.assertEqual(pigment[red:red+4], bytes([255, 0, 0, 255]))
        self.invoke("relief", data, dst)
        detail = dst.read_bytes()
        self.assertEqual(len(detail), 512*512*4)
        def at(x, y, c):
            return detail[(y*512 + x)*4 + c]
        self.assertEqual([at(90, 92, i) for i in range(3)], [128, 128, 255])
        self.assertLess(at(126, 92, 0), 128)
        self.assertLess(at(90, 318, 1), 128)
        self.assertGreater(at(0, 92, 0), 128)
        self.assertGreater(at(90, 0, 1), 128)
        self.assertLess(at(126, 92, 2), 255)
        self.assertGreater(at(126, 92, 3), at(400, 92, 3))
        self.invoke("relief", data, dst)
        self.assertEqual(dst.read_bytes(), detail)

    def test_rejects_before_publish_and_recovers(self):
        dst = self.dir / "prior.rgba"
        data = fixture()
        bad = (b"broken", data[:95], fixture(512, 513), fixture(511, 511),
               fixture(alpha=255), fixture(2048, 2048, alpha=254), fixture(keyed=True))
        for mode in ("pigment", "relief"):
            dst.write_bytes(b"last good")
            for item in bad:
                self.invoke(mode, item, dst, ok=False)
                self.assertEqual(dst.read_bytes(), b"last good")
            self.invoke(mode, data, dst)
            self.assertGreater(dst.stat().st_size, 1000000)
        directory = self.dir / "folder.rgba"
        directory.mkdir()
        (directory / "keep").write_bytes(b"keep")
        self.invoke("relief", data, directory, ok=False)
        self.assertEqual((directory / "keep").read_bytes(), b"keep")


if __name__ == "__main__":
    unittest.main()
