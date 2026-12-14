"""Run the native Metal route against a new disposable directory only."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def verify(binary, root):
    pids = set()

    def run(mode):
        child = subprocess.run([binary, "--snapshot-route-check", mode], cwd=root, check=True,
                               stdout=subprocess.PIPE, timeout=15, text=True)
        rows = [line.split(" ", 3) for line in child.stdout.splitlines() if line.startswith("Checkpoint ")]
        require(len(rows) == (2 if mode == "--record-slot" else 1), "receipt count")
        pid = rows[0][1]
        require(pid not in pids and all(row[1] == pid for row in rows), "fresh process")
        pids.add(pid)
        return [(json.loads(row[3]), row[2]) for row in rows]

    middle, goal = run("--record-slot")
    for tick, (state, digest) in [(8, middle), (16, goal)]:
        require(state == dict(tick=tick, player=[1e12 + 1 + tick / 8, -0.375, -1e12 - 5.75],
                              sector=1, reached=tick == 16) and len(digest) == 64, "route state")
    slot = root / "aegis-route-disposable"
    require(sum(p.stat().st_size for p in slot.iterdir()) <= 4096, "slot budget")
    require(run("--restore-slot") == [goal], "goal pixels or state")
    prior, latest = slot / "checkpoint-1", slot / "checkpoint-0"
    original = prior.read_bytes()
    latest.write_bytes(latest.read_bytes()[:-1])
    require(run("--restore-slot") == [middle] and prior.read_bytes() == original, "fallback pixels or state")
    print(json.dumps(dict(processes=sorted(pids), goal=goal, fallback=middle)))


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="aegis-route-") as directory:
        verify(Path(sys.argv[1]).resolve(), Path(directory))
