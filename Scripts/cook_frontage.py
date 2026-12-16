"""Bake seeded architectural repeats into local millimetre box instances."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import tempfile

from cook_landscape import unique


def integer(n, lo, hi):
    if type(n) is not int or not lo <= n <= hi:
        raise ValueError("out of range integer")
    return n


def vector(v, lo, hi):
    if type(v) is not list or len(v) != 3:
        raise ValueError("expected three millimetre components")
    return [integer(x, lo, hi) for x in v]


def bake(raw):
    if len(raw) > 32768:
        raise ValueError("brief exceeds 32 KiB")
    doc = json.loads(raw, object_pairs_hook=unique)
    if type(doc) is not dict or set(doc) != {"version", "seed", "modules"}:
        raise ValueError("expected version, seed, modules")
    integer(doc["version"], 1, 1)
    seed = integer(doc["seed"], 0, 2**32-1)
    modules = doc["modules"]
    if type(modules) is not dict or not 1 <= len(modules) <= 16:
        raise ValueError("invalid module count")
    result = {}
    for name, runs in modules.items():
        if not re.fullmatch("[a-z][a-z0-9-]{0,31}", name) or type(runs) is not list or not 1 <= len(runs) <= 64:
            raise ValueError("invalid module")
        boxes = []
        for j, run in enumerate(runs):
            if type(run) is not list or len(run) != 5:
                raise ValueError("expected count, first centre, pitch, dimensions and slots")
            count, start, step, size, slots = run
            integer(count, 1, 64)
            start, step = (vector(v, -64000, 64000) for v in (start, step))
            size = vector(size, 1, 64000)
            if (len(boxes)+count > 128 or (count > 1 and not any(step))
                    or type(slots) is not list or not 1 <= len(slots) <= 16):
                raise ValueError("invalid repeat or material budget")
            for slot in slots:
                integer(slot, 0, 15)
            for i in range(count):
                pos = [integer(x+i*d, -64000, 64000) for x, d in zip(start, step)]
                key = hashlib.sha256(f"{seed}/{name}/{j}/{i}".encode()).digest()
                boxes.append(pos+size+[slots[int.from_bytes(key[:4], "big") % len(slots)]])
        result[name] = boxes
    payload = dict(version=1, sourceSHA256=hashlib.sha256(raw).hexdigest(), modules=result)
    return json.dumps(payload, sort_keys=True, separators=(",", ":"))+"\n"


def cook(source, target):
    if source.resolve() == target.resolve() or (target.exists() and source.samefile(target)):
        raise ValueError("source and output must differ")
    with source.open("rb") as stream:
        data = bake(stream.read(32769))
    with tempfile.NamedTemporaryFile(dir=target.parent, delete=False) as tmp:
        path = Path(tmp.name)
        try:
            tmp.write(data.encode())
            tmp.close()
            path.replace(target)
        finally:
            path.unlink(missing_ok=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("target", type=Path)
    args = parser.parse_args()
    cook(args.source, args.target)
