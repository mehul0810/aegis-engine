#!/usr/bin/env python3
"""Compare two fresh static exports to tracked packs without running asset code."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import stat


def read(path, limit=4 * 1024 * 1024):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as stream:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or not 0 < info.st_size <= limit:
            raise ValueError("expected a bounded regular file")
        data = stream.read(limit + 1)
        if len(data) != info.st_size:
            raise ValueError("file changed during read")
        return (info.st_dev, info.st_ino), data


def digest(data):
    return hashlib.sha256(data).hexdigest()


def verify(args):
    if not re.fullmatch("[0-9a-f]{40}", args.revision) or not 1 <= len(args.tool) <= 128:
        raise ValueError("expected a full commit and tool version")
    if not 1 <= len(args.pack) <= 16 or len(set(args.pack)) != len(args.pack):
        raise ValueError("expected 1–16 distinct names")
    outputs = []
    for name in sorted(args.pack):
        if not re.fullmatch(r"[A-Za-z0-9_-]{1,96}\.mesh\.json", name):
            raise ValueError("expected a simple .mesh.json name")
        copies = [read(root / name) for root in (args.reference, args.first, args.second)]
        if len({key for key, _ in copies}) != 3:
            raise ValueError("exports must be separate files")
        if len({digest(data) for _, data in copies}) != 1:
            raise ValueError("pack mismatch")
        data = copies[0][1]
        obj = json.loads(data)
        if not isinstance(obj, dict) or type(obj.get("version")) is not int or obj["version"] != 5:
            raise ValueError("expected v5")
        outputs.append(dict(nameSha256=digest(name.encode()), bytes=len(data),
                            sha256=digest(data), version=5))
    return dict(schemaVersion=1, consumerRevision=args.revision, tool=args.tool,
                recipeSha256=digest(read(args.recipe, 1024 * 1024)[1]), outputs=outputs)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for label in ("recipe", "reference", "first", "second"):
        parser.add_argument(label, type=Path)
    parser.add_argument("--pack", action="append", required=True)
    parser.add_argument("--revision", required=True)
    parser.add_argument("--tool", required=True)
    try:
        print(json.dumps(verify(parser.parse_args()), sort_keys=True))
    except (OSError, ValueError, RecursionError) as error:
        parser.exit(1, "Static verification failed: " + type(error).__name__ + "\n")
