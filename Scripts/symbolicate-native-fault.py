#!/usr/bin/env python3
"""Symbolicate explicit image offsets in one trusted local arm64 build. Never scan system reports."""

import hashlib
import json
from pathlib import Path
import re
import struct
import subprocess
import sys

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Samples/PinnedScene/Scripts"))
from phase_runner import run_phase


MAX_FRAMES = 32
UUID_PATTERN = r"[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}"


def tool(name, *args):
    return run_phase("symbolication", ["/usr/bin/xcrun", name, *args],
                     capture_stdout=True, max_stdout_bytes=131072, timeout=10,
                     stdin_target=subprocess.DEVNULL, stderr_target=subprocess.DEVNULL, quiet=True)


MH_EXECUTE = 2
MH_DSYM = 10


def validate_image(image, expected, file_type):
    if not image.is_file() or not 0 < image.stat().st_size <= 512 * 1024 * 1024:
        raise ValueError("missing or oversized image")
    # The executable's own symbol table can resolve names with the same
    # UUID. Do not accept it in place of the DWARF companion.
    with image.open("rb") as stream:
        header = stream.read(16)
    if len(header) != 16 or struct.unpack("<II4xI", header) != (0xFEEDFACF, 0x0100000C, file_type):
        raise ValueError("unexpected thin arm64 Mach-O type")
    # Reject multi-architecture and ambiguous results, including a matching
    # UUID in only one slice. The v1 lookup supports thin arm64 releases.
    line = tool("dwarfdump", "--uuid", image).strip()
    if not re.fullmatch(r"UUID: " + expected + r" \(arm64\) [^\r\n]+", line, re.I):
        raise ValueError("image mismatch")


def code_limits(layout):
    # Offsets reported by the OS are relative to the image, not file offsets.
    bases = re.findall(r"^ *segname __TEXT\n +vmaddr (0x[0-9a-fA-F]+)\n", layout, re.M)
    code = re.findall(r"^ *sectname __text\n +segname __TEXT\n +addr (0x[0-9a-fA-F]+)\n"
                      r" +size (0x[0-9a-fA-F]+)\n", layout, re.M)
    if len(bases) != 1 or len(code) != 1:
        raise ValueError("missing code section")
    start = int(code[0][0], 16) - int(bases[0], 16)
    end = start + int(code[0][1], 16)
    if not 0 <= start < end <= 512 * 1024 * 1024:
        raise ValueError("invalid code section")
    return start, end


def lookup(binary, image_uuid, offsets):
    if not re.fullmatch(UUID_PATTERN, image_uuid) or not 1 <= len(offsets) <= MAX_FRAMES:
        raise ValueError("invalid lookup")
    if any(not re.fullmatch(r"0x[0-9a-fA-F]{1,16}", value) for value in offsets):
        raise ValueError("invalid offset")
    image = Path(binary).resolve(strict=True)
    symbols = Path(str(image) + ".dSYM") / "Contents/Resources/DWARF" / image.name
    validate_image(image, image_uuid, MH_EXECUTE)
    validate_image(symbols, image_uuid, MH_DSYM)
    start, end = code_limits(tool("otool", "-l", image))
    values = [int(value, 16) for value in offsets]
    if any(value % 4 or value < start or value + 4 > end for value in values):
        raise ValueError("offset outside executable instructions")
    lines = tool("atos", "-arch", "arm64", "-o", symbols, "-offset", *map(hex, values)).splitlines()
    if len(lines) != len(values):
        raise ValueError("incomplete output")

    frames = []
    local = []
    for value, line in zip(values, lines):
        symbol, separator, _ = line.partition(" (in " + image.name + ")")
        if not separator or not symbol or symbol.startswith(("0x", "???")) or not symbol.isprintable():
            raise ValueError("unresolved frame")
        frames.append({"imageOffset": value, "symbolSha256": hashlib.sha256(symbol.encode()).hexdigest()})
        local.append(symbol)
    return {"schemaVersion": 1, "kind": "localSymbolLookup", "architecture": "arm64",
            "imageUUID": image_uuid.lower(), "frames": frames}, local


def main(args):
    show = args[:1] == ["--show-local-symbols"]
    if show:
        args = args[1:]
    if not 3 <= len(args) <= MAX_FRAMES + 2:
        sys.exit("Usage: symbolicate-native-fault.py [--show-local-symbols] BINARY IMAGE_UUID 0xOFFSET [...]")
    try:
        report, symbols = lookup(args[0], args[1], args[2:])
    except (OSError, RuntimeError, ValueError):
        sys.exit("Lookup refused. Check the matching arm64 executable, dSYM, image UUID and code offsets.")
    if show:
        for symbol in symbols:
            print(symbol, file=sys.stderr)
    print(json.dumps(report, sort_keys=True, separators=(",", ":")))


if __name__ == "__main__":
    main(sys.argv[1:])
