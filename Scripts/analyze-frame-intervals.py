#!/usr/bin/env python3
"""Summarize a normalized text file of presentation intervals in milliseconds."""

import argparse
import math
from pathlib import Path
import re
import sys

MAX_BYTES = 1_048_576
MAX_SAMPLES = 100_000
DECIMAL = re.compile(r"[0-9]+(?:\.[0-9]+)?", re.ASCII)


def target_fps(text):
    try:
        fps = int(text)
    except ValueError:
        raise argparse.ArgumentTypeError("FPS must be an integer between 30 and 120")
    if not 30 <= fps <= 120:
        raise argparse.ArgumentTypeError("FPS must be an integer between 30 and 120")
    return fps


def read_intervals(path):
    with path.open("rb") as handle:
        raw = handle.read(MAX_BYTES + 1)
    if len(raw) > MAX_BYTES:
        raise ValueError("file exceeds 1 MiB")
    lines = raw.decode("ascii").split("\n")
    if lines[-1] == "":
        lines.pop()
    if not lines or len(lines) > MAX_SAMPLES:
        raise ValueError("expected 1 to 100000 intervals")
    samples = []
    for number, line in enumerate(lines, 1):
        if not DECIMAL.fullmatch(line):
            raise ValueError(f"line {number}: expected one nonnegative decimal number in milliseconds")
        value = float(line)
        if not math.isfinite(value):
            raise ValueError(f"line {number}: interval must be finite")
        samples.append(value)
    return samples


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("intervals", type=Path)
    parser.add_argument("--fps", type=target_fps, default=60, metavar="30..120",
                        help="target FPS for the interval budget (default: 60)")
    args = parser.parse_args()
    try:
        samples = read_intervals(args.intervals)
    except (OSError, ValueError) as error:
        print(f"Cannot analyze: {error}", file=sys.stderr)
        return 2
    samples.sort()
    count = len(samples)

    def rank(percent):
        return samples[(count * percent + 99) // 100 - 1]

    print(f"Presentation intervals: {count}")
    print(f"p50: {rank(50):.3f} ms | p95: {rank(95):.3f} ms | "
          f"p99: {rank(99):.3f} ms | max: {samples[-1]:.3f} ms")
    budget_ms = 1000.0 / args.fps
    print(f"Over 1000/{args.fps} ms: {sum(value > budget_ms for value in samples)}/{count}")
    print("Statistics describe supplied intervals only; capture validity, workload and hardware are not verified.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
