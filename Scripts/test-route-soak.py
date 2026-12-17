"""Watch two bounded runs of the native offscreen route. No network or real saves."""
import math
import os
from pathlib import Path
import selectors
import statistics
import subprocess
import sys
import time


def summarize(rows):
    if not 30 <= len(rows) <= 600 or len(rows[-1]) != 10 or rows[-1][1] < 300:
        raise ValueError("incomplete soak")
    previous = 0
    for pair, row in enumerate(rows, 1):
        if (len(row) != 10 or any(not math.isfinite(v) or v < 0 for v in row)
                or row[0] != pair or not previous < row[1] <= previous + 15
                or row[2] != 390  # 192 original draws plus three matched rig controls per session
                or not 0 < row[3] <= row[4] or not 0 < row[5] <= row[6]
                or row[7] <= 0 or row[9] <= 0):
            raise ValueError(f"invalid soak pair {pair}")
        previous = row[1]
    measured = rows[4:]
    print("sessions", len(rows)*2, "seconds", rows[-1][1], "draws", sum(r[2] for r in rows))
    for column, name in enumerate(("cpu95", "cpu99", "gpu95", "gpu99"), 3):
        maximum = max(r[column] for r in rows)
        print(name, "worst pair ms", maximum)
        if column in (3, 5) and maximum >= 33.34:
            raise ValueError(f"{name} exceeded")
    for column, (name, limit) in enumerate((("footprint", 64 << 20), ("metal", 32 << 20), ("fd", 8)), 7):
        values = [r[column] for r in measured]
        drift = statistics.median(values[-5:]) - statistics.median(values[:5])
        print(name, "sampled max", max(values), "median change", drift)
        if drift > limit:
            raise ValueError(f"{name} growth exceeded")


def watch(binary):
    rows, pending = [], b""
    with subprocess.Popen([binary, "--snapshot-route-check", "--offscreen"],
                          env=dict(os.environ, AEGIS_ROUTE_SOAK="1"), stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT) as child, selectors.DefaultSelector() as poll:
        try:
            poll.register(child.stdout, selectors.EVENT_READ)
            deadline = time.monotonic() + 15
            while True:
                if not poll.select(max(0, deadline - time.monotonic())) or time.monotonic() > deadline:
                    raise TimeoutError(f"no pair completion after {len(rows)} pairs")
                chunk = os.read(child.stdout.fileno(), 65536)
                if not chunk:
                    break
                lines = (pending + chunk).split(b"\n")
                pending = lines.pop()
                if len(pending) > 65536:
                    raise ValueError("oversized output")
                for line in lines:
                    if line.startswith(b"SOAK "):
                        if len(rows) >= 600:
                            raise ValueError("pair overflow")
                        rows.append(list(map(float, line.split()[1:])))
                        print(line.decode("ascii"), flush=True)
                        deadline = time.monotonic() + 15
                    elif b"error" in line.lower() or b"failed" in line.lower():
                        print(line[:512].decode(errors="replace"), file=sys.stderr)
            if child.wait(timeout=15) or pending:
                raise ValueError("route exited abnormally")
        finally:
            if child.poll() is None:
                child.kill()
    summarize(rows)


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("pass the release aegis-demo executable")
    for _ in range(2):
        watch(Path(sys.argv[1]).resolve(strict=True))
