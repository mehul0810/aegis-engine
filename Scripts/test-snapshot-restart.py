"""Run the native Metal route against a new disposable directory only."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def verify(binary, root, autosave=False, preview=False):
    pids = set()
    intervals = []

    def run(mode):
        args = [binary, "--snapshot-route-check", mode]
        if mode == "--autosave-slot" and preview:
            args.append("--preview")
        child = subprocess.run(args, cwd=root, stdout=subprocess.PIPE,
                               timeout=30 if mode == "--autosave-slot" else 15, text=True)
        if child.returncode:
            for line in child.stdout.splitlines():
                if line.startswith(("Autosave intervals ", "Joined drawable callbacks ")):
                    print(line, file=sys.stderr)
            child.check_returncode()
        if mode == "--autosave-slot":
            lines = child.stdout.splitlines()
            require(sum("reset and drained" in line for line in lines) == 2, "incomplete drain")
            if preview:
                require(sum(line.startswith("Joined drawable callbacks 53 ") for line in lines) == 2,
                        "incomplete display evidence")
            reports = [line.removeprefix("Autosave intervals ") for line in lines
                       if line.startswith("Autosave intervals ")]
            require(len(reports) == 1, "interval report")
            intervals.extend(json.loads(reports[0]))
            require([(r["tick"], r["saving"]) for r in intervals] ==
                    [(8, False), (16, False), (8, True), (16, True)], "unmatched intervals")
            for r in intervals:
                require(0 <= r["submitMS"] <= 5 and r["wallMS"] >= r["submitMS"], "submission")
                if preview:
                    require(r["second"] == r["first"] + 1 and 0 < r["presentedMS"] <= 100, "display interval")
                else:
                    require(not {"first", "second", "presentedMS"}.intersection(r), "unexpected display claim")
        rows = [line.split(" ", 3) for line in child.stdout.splitlines() if line.startswith("Checkpoint ")]
        require(len(rows) == (1 if mode == "--restore-slot" else 2), "receipt count")
        pid = rows[0][1]
        require(pid not in pids and all(row[1] == pid for row in rows), "fresh process")
        pids.add(pid)
        return [(json.loads(row[3]), row[2]) for row in rows]

    middle, goal = run("--autosave-slot" if autosave else "--record-slot")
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
    report = dict(processes=sorted(pids), goal=goal, fallback=middle)
    if autosave:
        report["intervals"] = intervals
    print(json.dumps(report))


if __name__ == "__main__":
    require(sys.argv[2:] in ([], ["--autosave"], ["--autosave", "--preview"]), "unexpected arguments")
    with tempfile.TemporaryDirectory(prefix="aegis-route-") as directory:
        verify(Path(sys.argv[1]).resolve(), Path(directory), "--autosave" in sys.argv[2:], "--preview" in sys.argv[2:])
