#!/usr/bin/env python3
"""Compare matching AEGIS offscreen benchmark logs. Not a display performance gate."""

import argparse
from decimal import Decimal, InvalidOperation
from pathlib import Path
import re
import sys

HEADER = re.compile(r"AEGIS native offscreen smoke benchmark \| ([^|\n]+) \| (\d+)×(\d+)")
TIMINGS = re.compile(
    r"(GPU|CPU submission \+ GPU wait): median (\d+\.\d+) ms \| p95 (\d+\.\d+)"
    r" \| p99 (\d+\.\d+) \| max (\d+\.\d+) \| over 33\.33 ms: (\d+)/(\d+)"
)
ROUTE = "Walk → enter → drive → goal: passed. Metal readback: nonempty and changed with view."
LABELS = ("GPU", "CPU submission + GPU wait")


def read_log(file):
    with file.open("rb") as handle:
        raw = handle.read(65_537)
    if len(raw) > 65_536:
        raise ValueError(f"{file}: benchmark log exceeds 64 KiB")
    lines = raw.decode("utf-8").splitlines()
    headers = [m.groups() for line in lines if (m := HEADER.fullmatch(line))]
    paths = [line[6:] for line in lines if line.startswith("Path: ")]
    cameras = [line[8:] for line in lines if line.startswith("Camera: ")]
    if len(headers) != 1 or len(paths) != 1 or len(cameras) > 1 or lines.count(ROUTE) != 1:
        raise ValueError(f"{file}: expected exactly one successful benchmark run")
    device, width, height = headers[0]
    if not device.strip() or not 320 <= int(width) <= 4096 or not 200 <= int(height) <= 2160:
        raise ValueError(f"{file}: invalid GPU label or resolution")
    if paths[0] not in ("direct SDR", "HDR scene + SDR resolve"):
        raise ValueError(f"{file}: unrecognized rendering path")
    camera = cameras[0] if cameras else "legacy"  # Older logs used the legacy camera.
    if camera not in ("legacy", "continuity"):
        raise ValueError(f"{file}: unrecognized camera mode")
    timings, counts = {}, set()
    for line in lines:
        if not (m := TIMINGS.fullmatch(line)):
            continue
        label, *values, over, count = m.groups()
        if label in timings:
            raise ValueError(f"{file}: repeated timing section")
        values = tuple(map(Decimal, values))
        count, over = int(count), int(over)
        if values != tuple(sorted(values)) or not 0 <= over <= count or not 20 <= count <= 1200:
            raise ValueError(f"{file}: inconsistent timings or frame counts")
        timings[label] = values, over
        counts.add(count)
    if set(timings) != set(LABELS) or len(counts) != 1:
        raise ValueError(f"{file}: missing or mismatched timing sections")
    return (*headers[0], paths[0], camera, counts.pop()), timings


def parse_noise(value):
    try:
        noise = Decimal(value)
    except InvalidOperation as error:
        raise argparse.ArgumentTypeError("expected a decimal noise band") from error
    if not noise.is_finite() or noise < 0:
        raise argparse.ArgumentTypeError("p95 noise must be finite and nonnegative")
    return noise


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("baseline", type=Path)
    parser.add_argument("candidate", type=Path)
    parser.add_argument("--p95-noise-ms", type=parse_noise,
                        help="Fail if GPU or wall p95 increases beyond this preselected absolute noise band")
    args = parser.parse_args()
    noise = args.p95_noise_ms
    regressed = False
    try:
        base_config, base = read_log(args.baseline)
        candidate_config, candidate = read_log(args.candidate)
        if base_config != candidate_config:
            raise ValueError("logs must match GPU label, resolution, rendering path, camera mode and sample count")
    except (OSError, ValueError) as error:
        print(f"Cannot compare: {error}", file=sys.stderr)
        return 2
    for label in LABELS:
        print(label)
        before_stats, before_over = base[label]
        after_stats, after_over = candidate[label]
        if noise is not None:
            delta = after_stats[1] - before_stats[1]
            regressed |= delta > noise
            print(f"  p95 noise band {noise:g} ms, delta {delta:+} ms: {'REGRESSION' if delta > noise else 'within band'}")
        for name, before, after in zip(("median", "p95", "p99", "max"), before_stats, after_stats):
            print(f"  {name}: {before:.2f} → {after:.2f} ms ({after - before:+.2f} ms)")
        print(f"  frames over 33.33 ms: {before_over} → {after_over} of {base_config[-1]}")
    print("Compare runs on the same Mac and under similar conditions. Offscreen timings do not establish display FPS.")
    return int(regressed)


if __name__ == "__main__":
    sys.exit(main())
