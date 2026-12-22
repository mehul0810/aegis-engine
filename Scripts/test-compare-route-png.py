"""Small, original RGBA fixtures for the macOS checkpoint reader."""
import hashlib
import json
import math
from pathlib import Path
import struct
import subprocess
import tempfile
import zlib


def png(red, level=6, pixels=None):
    def chunk(kind, data):
        return (struct.pack(">I", len(data)) + kind + data
                + struct.pack(">I", zlib.crc32(kind + data)))

    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 2, 1, 8, 6, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(pixels or bytes([0, 1, 2, 3, 255, red, 0, 0, 255]), level))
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

    def inspect_bgra():
        return subprocess.run([tool, "--inspect-bgra", "2", "1", second, name], capture_output=True, timeout=15)

    image.write_bytes(png(17))
    inspection = json.loads(inspect_bgra().stdout)
    digest = hashlib.sha256(bytes([3, 2, 1, 255, 0, 0, 17, 255])).hexdigest()
    assert inspection["frames"] == [{"name": name, "bgra": digest}]
    image.write_bytes(png(17, pixels=bytes([0, 1, 2, 3, 255, 17, 0, 0, 254])))
    assert b"expected opaque" in inspect_bgra().stderr
    image.unlink()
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
    def report(mode, status):
        result = subprocess.run([tool, mode, "2", "1", first, second, name],
                                capture_output=True, text=True, timeout=15)
        if result.returncode != status or result.stderr:
            raise RuntimeError(result)
        return json.loads(result.stdout)

    image.write_bytes(png(17, 0))
    replay = report("--replay", 0)
    single = json.loads(subprocess.check_output([tool, "--inspect", "2", "1", first, name], timeout=15))
    assert "allPixelsMatched" not in single and len(single["frames"]) == 1
    pair = report("--quality", 0)["frames"][0]
    assert single["frames"][0]["rgba"] == pair["candidateRGBA"] == pair["referenceRGBA"]
    frame = replay["frames"][0]
    assert replay["allPixelsMatched"] and frame["matched"]
    assert frame["reference"]["pngSHA256"] != frame["candidate"]["pngSHA256"]

    image.write_bytes(png(18))
    changed = report("--replay", 1)
    assert not changed["allPixelsMatched"]
    assert changed["frames"][0]["firstChange"] == {"channel": 0, "x": 1, "row": 0}
    image.write_bytes(png(0, pixels=bytes([0, 0, 0, 0, 255, 255, 255, 255, 255])))
    measured = report("--measure", 0)["frames"][0]["candidate"]
    assert measured["pngSHA256"] == hashlib.sha256(image.read_bytes()).hexdigest()
    assert measured["meanLinearRGB"] == [0.5, 0.5, 0.5]
    assert math.isclose(measured["meanLuminance"], 0.5)
    assert math.isclose(measured["contrast"], 0.5)
    assert measured["highlightFractionAt0_9"] == 0.5
    assert math.isclose(measured["meanAdjacentLuminanceDelta"], 1)
    print("PNG comparison, controls and recovery passed")

    # Native vs reconstructed controls. Compression alone is not drift.
    pristine = image.read_bytes()
    (first / name).write_bytes(pristine)
    same = report("--quality", 0)["frames"][0]["difference"]
    assert same["rgbMAE"] == 0 and math.isclose(same["blockSSIM"], 1)
    (first / "two.png").write_bytes(pristine)
    (second / "two.png").write_bytes(png(0, pixels=bytes([0, 255, 255, 255, 255, 0, 0, 0, 255])))
    pair = json.loads(subprocess.check_output([tool, "--sequence", "2", "1", first, second,
                                               name, "two.png"], timeout=15))["frames"]
    assert "temporalResidualMAE" not in pair[0]["difference"]
    inverted = pair[1]["difference"]
    assert inverted["rgbMAE"] == 1 and inverted["blockSSIM"] < 0
    assert math.isclose(inverted["temporalResidualMAE"], 1)
    print("Paired structure and temporal residual controls passed")
