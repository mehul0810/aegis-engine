#!/usr/bin/env python3
"""Evaluate one bounded native lap trace. Never issue a qualification record."""
import argparse
import hashlib
import json
import math
import os
from pathlib import Path
import re
import stat
import struct
import sys


def require(value):
    if not value:
        raise ValueError("invalid or incomplete session")


def unique(pairs):
    result = dict(pairs)
    require(len(result) == len(pairs))
    return result


def number(value):
    require(type(value) in (int, float) and math.isfinite(value) and value > 0)
    return value


def open_regular(path, limit):
    """Open a bounded regular file without following the final symlink."""
    fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
    try:
        info = os.fstat(fd)
        require(stat.S_ISREG(info.st_mode) and 0 < info.st_size <= limit)
        return os.fdopen(fd, "rb"), info.st_size
    except BaseException:
        os.close(fd)
        raise


def read_profile(profile):
    source, profile_size = open_regular(profile, 4096)
    with source:
        raw = source.read(4097)
    require(len(raw) == profile_size)
    limits = json.loads(raw, object_pairs_hook=unique)
    require(isinstance(limits, dict) and set(limits) == {
        "schemaVersion", "framesPerLap", "minimumFPS", "peakResidentBytes", "growthBytes", "p99FrameMS"})
    require(type(limits["schemaVersion"]) is int and limits["schemaVersion"] == 1)
    n = limits["framesPerLap"]
    require(type(n) is int and 2 <= n <= 1024)
    for key in ("minimumFPS", "peakResidentBytes", "p99FrameMS"):
        number(limits[key])
    require(type(limits["growthBytes"]) is int and limits["growthBytes"] >= 0)
    return limits, hashlib.sha256(raw).hexdigest()


def evaluate(profile, trace, duration, maximum_rss, *, candidate=None, session=None):
    require(duration in (15, 1800, 7200))
    require(type(maximum_rss) is int and 0 < maximum_rss <= 2**63 - 1)
    require((candidate is None) == (session is None))
    if candidate is not None:
        require(isinstance(candidate, str) and re.fullmatch("[0-9a-f]{64}", candidate))
        require(type(session) is int and session in (1, 2, 3))
    limits, profile_sha = read_profile(profile)
    n = limits["framesPerLap"]
    digest = hashlib.sha256()
    # Hash presentation times independently of JSON layout, headers and memory samples.
    time_digest = hashlib.sha256() if candidate is not None else None
    previous = first = initial = 0
    intervals = []
    over_limit = streak = longest = worst_ms = worst_frame = 0
    laps = peak_gpu = total_bytes = 0
    stream, trace_size = open_regular(trace, 96 * 1024 * 1024)
    with stream:
        for line_number, line in enumerate(iter(lambda: stream.readline(32769), b""), 1):
            total_bytes += len(line)
            require(total_bytes <= 96 * 1024 * 1024)
            require(len(line) <= 32768 and line.endswith(b"\n"))
            digest.update(line)
            row = json.loads(line, object_pairs_hook=unique)
            if candidate is not None and line_number == 1:
                require(row == dict(schemaVersion=1, candidateSHA256=candidate, session=session)
                        and type(row["schemaVersion"]) is int and type(row["session"]) is int)
                continue
            laps += 1
            require(laps * n <= (duration + 20) * 240)
            require(isinstance(row, dict) and set(row) == {"lap", "timestamps", "residentBytes", "gpuBytes"})
            require(type(row["lap"]) is int and row["lap"] == laps)
            times = row["timestamps"]
            require(isinstance(times, list) and len(times) == n)
            for stamp in times:
                require(1e-6 <= number(stamp) <= 1e12 and stamp > previous)
                if previous:
                    interval = (stamp - previous) * 1000
                    intervals.append(interval)
                    if interval > worst_ms:
                        worst_ms = interval
                        worst_frame = len(intervals) + 1
                    if interval > limits["p99FrameMS"]:
                        over_limit += 1
                        streak += 1
                        longest = max(longest, streak)
                    else:
                        streak = 0
                else:
                    first = stamp
                previous = stamp
            if time_digest is not None:
                time_digest.update(struct.pack(f">{n}d", *times))
            resident = row["residentBytes"]
            require(type(resident) is int and 0 < resident <= maximum_rss)
            require(type(row["gpuBytes"]) is int and 0 < row["gpuBytes"] <= 2**63 - 1)
            peak_gpu = max(peak_gpu, row["gpuBytes"])
            if laps == 1:
                initial = resident
    require(total_bytes == trace_size)
    elapsed = previous - first
    require(laps >= 2 and duration <= elapsed <= duration + 20)
    intervals.sort()
    def percentile(p):
        return intervals[math.ceil(len(intervals) * p / 100) - 1]
    measured = dict(p99FrameMS=percentile(99), peakResidentBytes=maximum_rss,
                    growthBytes=max(0, resident - initial))
    failures = [key for key in measured if measured[key] > limits[key]]
    fps = len(intervals) / elapsed
    if fps < limits["minimumFPS"]:
        failures.append("minimumFPS")
    binding = {} if time_digest is None else dict(candidateSHA256=candidate, session=session,
                                                  frameTimesSHA256=time_digest.hexdigest())
    return dict(schemaVersion=1, seconds=elapsed, laps=laps, frames=laps*n, fps=fps,
                p50FrameMS=percentile(50), p95FrameMS=percentile(95), maxFrameMS=intervals[-1],
                intervalsOverP99Limit=over_limit, longestOverLimitRun=longest, firstWorstFrame=worst_frame,
                sampledPeakGPUBytes=peak_gpu, **measured, failed=failures,
                captureSHA256=digest.hexdigest(), profileSHA256=profile_sha,
                promotion=False, **binding)


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("profile", type=Path)
    parser.add_argument("trace", type=Path)
    parser.add_argument("--seconds", type=int, choices=(15, 1800, 7200), required=True)
    parser.add_argument("--maximum-rss", type=int, required=True)
    parser.add_argument("--candidate-sha256", help="Require a bound trace for this runtime candidate")
    parser.add_argument("--session", type=int, choices=(1, 2, 3), help="Expected session ordinal")
    args = parser.parse_args()
    try:
        result = evaluate(args.profile, args.trace, args.seconds, args.maximum_rss,
                          candidate=args.candidate_sha256, session=args.session)
    except (ValueError, OSError, OverflowError, RecursionError):
        print('{"status":"invalid","promotion":false}')
        return 2
    print(json.dumps(result, allow_nan=False, sort_keys=True))
    return int(bool(result["failed"]))


if __name__ == "__main__":
    sys.exit(main())
