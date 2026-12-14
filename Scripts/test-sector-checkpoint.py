#!/usr/bin/env python3
"""Run a disposable sector save across independent native processes on macOS."""
import hashlib
import json
from pathlib import Path
import re
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
DEMO = ROOT / ".build/release/aegis-demo"
BUDGET = dict(operationMS=50, processMS=3000, peakRSSBytes=268435456, slotBytes=4096)


def checksum(data):
    return hashlib.sha256(data).hexdigest()


def require(ok, reason):
    if not ok:
        raise ValueError(reason)


def check(slot):
    runs = []

    def run(action, code=0):
        start = time.monotonic()
        child = subprocess.run(["/usr/bin/time", "-l", str(DEMO), "--sector-checkpoint", action, str(slot)],
                               capture_output=True, timeout=10, check=False)
        elapsed = (time.monotonic() - start) * 1000
        require(child.returncode == code, f"{action} exited {child.returncode}, expected {code}")
        rss = int(re.search(rb"(\d+)\s+maximum resident set size", child.stderr)[1])
        state = json.loads(child.stdout) if not code else {}
        measured = dict(operationMS=state.get("operationMS", 0), processMS=elapsed,
                        peakRSSBytes=rss, slotBytes=sum(p.stat().st_size for p in slot.iterdir()))
        require(all(0 <= value <= BUDGET[key] for key, value in measured.items()), str(measured))
        if code:
            del measured["operationMS"]
        runs.append(dict(action=action, exit=code, measurements=measured, result=state))
        return state.get("state")

    middle = run("middle")
    require(middle["sectorIDs"] == [0, 1, 2] and not middle["beaconComplete"], "middle")
    good = slot / "checkpoint-1"
    latest = slot / "checkpoint-0"
    original = good.read_bytes()
    run("interrupt", 73)
    require((slot / "checkpoint.pending").is_file() and run("restore") == middle, "interruption")
    goal = run("goal")
    require(goal["beaconComplete"] and goal["sectorIDs"] == [1, 2] and run("restore") == goal, "restart")
    valid = latest.read_bytes()
    for damaged in (valid[:-1], valid[:12] + bytes([valid[12] ^ 1]) + valid[13:]):
        latest.write_bytes(damaged)
        require(run("restore") == middle and good.read_bytes() == original, "fallback")
        require(run("goal") == goal and run("restore") == goal, "repair")
    legacy = (3).to_bytes(8, "big") + b'{"version":1,"distance":9,"complete":false}'
    good.write_bytes(legacy + hashlib.sha256(legacy).digest())
    migrated = run("migrate")
    require(migrated == dict(version=2, playerMeters=9, sectorIDs=[0, 1, 2], beaconComplete=False)
            and run("restore") == migrated and json.loads(latest.read_bytes()[8:-32]) == migrated, "migration")
    require(len({r["result"]["pid"] for r in runs if not r["exit"]}) == len(runs) - 1, "process reuse")
    return runs


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="aegis-private-slot-") as tmp:
        result = check(Path(tmp))
        print(json.dumps(dict(schemaVersion=1, budget=BUDGET, binarySHA256=checksum(DEMO.read_bytes()),
                              scriptSHA256=checksum(Path(__file__).read_bytes()), runs=result), sort_keys=True))
