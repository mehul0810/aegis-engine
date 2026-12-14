"""Validate two independent sample exports, including a negative digest control."""
from hashlib import sha256
import json
from pathlib import Path
import subprocess
import sys
import tempfile


TICKS = (1, 8, 12, 16, 22, 25, 28, 32)


def verify(directory):
    frames = json.loads((directory / "frames.json").read_bytes())
    if tuple(item["tick"] for item in frames) != TICKS:
        raise ValueError("wrong checkpoint order")
    for frame in frames:
        tick = frame["tick"]
        extent = (512, 288) if tick in (22, 25) else (640, 360)
        data = (directory / f"tick-{tick}.bgra").read_bytes()
        if (frame["width"], frame["height"]) != extent or len(data) != extent[0] * extent[1] * 4:
            raise ValueError("wrong extent")
        if sha256(data).hexdigest() != frame["sha256"]:
            raise ValueError(f"changed pixels at {tick}")
    return frames


def export(binary, directory):
    directory.mkdir()
    command = [binary, "--snapshot-route-check", "--capture"]
    subprocess.run(command, cwd=directory, check=True, timeout=60)
    images = directory / "aegis-route-captures"
    frames = verify(images)
    # A second export in the same directory must refuse to overwrite the first.
    if subprocess.run(command, cwd=directory, capture_output=True, timeout=15).returncode == 0:
        raise ValueError("existing export accepted")
    if verify(images) != frames:
        raise ValueError("existing export changed")
    return frames


if __name__ == "__main__":
    binary = Path(sys.argv[1]).resolve()
    with tempfile.TemporaryDirectory(prefix="aegis-visual-") as path:
        root = Path(path)
        if export(binary, root / "first") != export(binary, root / "second"):
            raise ValueError("exports disagree")
        folder = root / "second/aegis-route-captures"
        with (folder / "tick-12.bgra").open("r+b") as image:
            first = image.read(1)[0]
            image.seek(0)
            image.write(bytes([first ^ 1]))
        try:
            verify(folder)
        except ValueError as error:
            if str(error) != "changed pixels at 12":
                raise
        else:
            raise ValueError("changed capture accepted")
        print("Two matching exports, overwrite and changed pixels rejected")
