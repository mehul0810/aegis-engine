#!/usr/bin/env python3
"""Run a disposable sector save across independent native processes on macOS."""
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
DEMO = ROOT / ".build/release/aegis-demo"
BUDGET = dict(operationMS=50, submitMS=5, processMS=3000, peakRSSBytes=268435456, slotBytes=4096)

# Lower only the disposable writer's soft limit. Keep diagnostics on pipes
# and ignore SIGXFSZ in that process so Darwin reports EFBIG to FileHandle.
LIMIT_WRITER = """
import os, resource, signal, sys
signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
_, hard = resource.getrlimit(resource.RLIMIT_FSIZE)
resource.setrlimit(resource.RLIMIT_FSIZE, (32, hard))
os.execv(sys.argv[1], sys.argv[1:])
"""


def checksum(data):
    return hashlib.sha256(data).hexdigest()


def require(ok, reason):
    if not ok:
        raise ValueError(reason)


def check(slot):
    runs = []

    def run(action, code=0, *, limited=False):
        command = [str(DEMO), "--sector-checkpoint", action, str(slot)]
        if limited:
            command = [sys.executable, "-I", "-S", "-c", LIMIT_WRITER, *command]
        start = time.monotonic()
        child = subprocess.run(["/usr/bin/time", "-l", *command],
                               capture_output=True, timeout=10, check=False)
        elapsed = (time.monotonic() - start) * 1000
        require(child.returncode == code, f"{action} exited {child.returncode}, expected {code}")
        if limited:
            require(not child.stdout and child.stderr.startswith(b"Checkpoint not saved: file size limit reached.\n")
                    and str(slot).encode() not in child.stderr and b"UserInfo" not in child.stderr,
                    "missing or unsafe storage diagnostic")
        rss = int(re.search(rb"(\d+)\s+maximum resident set size", child.stderr)[1])
        state = json.loads(child.stdout) if not code else {}
        measured = dict(processMS=elapsed,
                        peakRSSBytes=rss, slotBytes=sum(p.stat().st_size for p in slot.iterdir()))
        if not code:
            measured["operationMS"] = state["operationMS"]
        if action == "autosave" and not code:
            measured["submitMS"] = state["submitMS"]
            require(measured["submitMS"] <= measured["operationMS"], "invalid submission time")
        require(all(0 <= value <= BUDGET[key] for key, value in measured.items()), str(measured))
        runs.append(dict(action="limited-" + action if limited else action, exit=code,
                         measurements=measured, result=state))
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
    committed = {p.name: p.read_bytes() for p in slot.iterdir()}
    require(set(committed) == {good.name, latest.name}, "expected two committed generations")
    run("goal", 1, limited=True)
    require({p.name: p.read_bytes() for p in slot.iterdir()} == committed, "failed write changed storage")
    require(run("restore") == migrated and run("goal") == goal and run("restore") == goal,
            "file limit recovery")
    run("autosave", 1, limited=True)
    require(run("restore") == goal, "failed autosave changed the goal")
    require(run("autosave") == goal and run("restore") == middle, "autosave snapshot drift")
    pids = [r["result"]["pid"] for r in runs if not r["exit"]]
    require(len(set(pids)) == len(pids), "process reuse")
    return runs


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="aegis-private-slot-") as tmp:
        result = check(Path(tmp))
        print(json.dumps(dict(schemaVersion=1, budget=BUDGET, binarySHA256=checksum(DEMO.read_bytes()),
                              scriptSHA256=checksum(Path(__file__).read_bytes()), runs=result), sort_keys=True))
