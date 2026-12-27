"""Run the native Metal route against a new disposable directory only."""
import hashlib
import json
import resource
import time
from pathlib import Path
import subprocess
import sys
import tempfile


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def verify_legacy_bytes(record, state):
    expected = json.dumps(state, sort_keys=True, separators=(",", ":")).encode()
    require(record[8:-32] == expected, "non-deterministic legacy payload")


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
    verify_legacy_bytes(original, middle[0])
    verify_legacy_bytes(latest.read_bytes(), goal[0])
    latest.write_bytes(latest.read_bytes()[:-1])
    require(run("--restore-slot") == [middle] and prior.read_bytes() == original, "fallback pixels or state")
    report = dict(processes=sorted(pids), goal=goal, fallback=middle)
    if autosave:
        report["intervals"] = intervals
    print(json.dumps(report))


def verify_world(binary, root):
    """Only touch the files created by these child processes under the new temporary root."""
    calls, pids, intervals = [], set(), []
    slot = root / "aegis-route-disposable"
    prior, latest = slot / "checkpoint-1", slot / "checkpoint-0"
    reads = []

    def run(operation, *, status=0, version=None):
        legacy = operation.startswith("--")
        args = [binary, "--snapshot-route-check"] + ([operation] if legacy else ["--world-slot", operation])
        limit = 30 if operation == "autosave" else 15
        start = time.monotonic()
        child = subprocess.run(args, cwd=root, capture_output=True, timeout=limit, text=True)
        elapsed = time.monotonic() - start
        calls.append(dict(operation=operation, status=child.returncode, wallMS=elapsed * 1000))
        require(child.returncode == status and elapsed <= limit,
                f"{operation} returned {child.returncode} in {elapsed:.2f}s. {child.stderr[-500:]}")
        lines = child.stdout.splitlines()
        if status:
            require(not any(s.startswith(("Checkpoint ", "Successor ", "Reference ", "World storage ")) for s in lines),
                    "failed child reported success")
            diagnostic = child.stdout + child.stderr
            require(str(root) not in diagnostic and "PRIVATE-MARKER" not in diagnostic, "unredacted error")
            if status == 1:
                require("AEGIS demo failed" in child.stderr, "missing failure reason")
            return []
        storage = [s.split() for s in lines if s.startswith("World storage ")]
        require(len(storage) == int(version is not None), "storage receipt")
        if storage:
            stamp = storage[0]
            require(int(stamp[3]) == version and 0 <= float(stamp[4]) <= 100, "storage schema or time")
            reads.append(dict(operation=operation, sourceVersion=version, milliseconds=float(stamp[4])))
        frames = [s.split(" ", 3) for s in lines if s.startswith(("Checkpoint ", "Successor ", "Reference "))]
        count = {"autosave": 6, "restore": 2, "migrate": 0, "--record-slot": 2}[operation]
        require(len(frames) == count, "unexpected number of frames")
        sessions = 2 if operation == "autosave" else count // 2
        require(sum("reset and drained" in s for s in lines) == sessions, "incomplete shutdown")
        identifiers = {int(row[1]) for row in frames} | {int(s[2]) for s in storage}
        require(len(identifiers) == 1 and not pids.intersection(identifiers), "missing fresh process")
        pids.update(identifiers)
        if operation == "autosave":
            samples = [json.loads(s.removeprefix("Autosave intervals ")) for s in lines
                       if s.startswith("Autosave intervals ")]
            require(len(samples) == 1, "missing intervals")
            intervals.extend(samples[0])
            require([(s["tick"], s["saving"]) for s in intervals] ==
                    [(8, False), (28, False), (8, True), (28, True)], "unmatched world intervals")
            for sample in intervals:
                require(0 <= sample["submitMS"] <= 5 and sample["wallMS"] >= sample["submitMS"]
                        and not {"first", "second", "presentedMS"}.intersection(sample), "autosave interval")
        result = []
        for tag, _, digest, text in frames:
            require(len(digest) == 64 and all(c in "0123456789abcdef" for c in digest), "image hash")
            value = json.loads(text)
            if not legacy:
                tick = value["tick"]
                inbound = tick in (28, 29)
                reference = operation == "autosave" and tick in (16, 17)
                expected = "Reference" if reference else ("Successor" if tick % 2 else "Checkpoint")
                require(tick in (8, 9, 16, 17, 28, 29) and tag == expected,
                        "unexpected tick or phase")
                position = [1e12 + 1 + min(tick, 32 - tick) / 8, -0.375, -1e12 - 5.75]
                actor = dict(identity=103, appearance=103, speed=7.5,
                             cell=1 if inbound else 2, crossings=2 if inbound else 1)
                world = dict(actor=actor, generation=3 if inbound else 2, visitedCells=6 if tick < 16 else 14)
                require(value == dict(tick=tick, player=position, sector=0 if inbound else 1, reached=tick >= 16,
                                      world=world), "entity, objective or streamed state changed")
            result.append((value, digest))
        return result

    def files():
        data = {p.name: p.read_bytes() for p in slot.iterdir()}
        require(sum(map(len, data.values())) <= 4096, "storage budget")
        return data

    def restore(reference, version=2):
        before = files()
        actual = run("restore", version=version)
        require(actual == reference and files() == before, "state, next tick, pixels or files changed")

    def refuse(command):
        before = files()
        run(command, status=1)
        require(files() == before, "refusal changed save files")

    def payload(data):
        require(40 < len(data) <= 552 and hashlib.sha256(data[:-32]).digest() == data[-32:], "slot encoding")
        return json.loads(data[8:-32])

    def rewrap(data, body):
        framed = data[:8] + body
        return framed + hashlib.sha256(framed).digest()

    run("unknown", status=1)
    run("restore", status=1)
    require(not slot.exists(), "an invalid or missing slot was created")
    control = run("autosave")
    require([s["tick"] for s, _ in control] == [8, 9, 16, 17, 28, 29] and len({d for _, d in control}) == 6,
            "missing distinct checkpoints")
    saved = control[:2] + control[4:]
    original = files()
    require(set(original) == {prior.name, latest.name}, "unexpected generations")
    for index, path in enumerate((prior, latest)):
        record = original[path.name]
        require(int.from_bytes(record[:8], "big") == index + 1 and
                payload(record) == dict(version=2, state=saved[index * 2][0]), "wrong stored data")
    restore(saved[2:])
    refuse("autosave")
    refuse("migrate")
    refuse("--restore-slot")
    good = original[latest.name]
    # A valid checksum on a future or inconsistent record must not cause
    # silent fallback or allow a migration to overwrite it.
    for path, bad in (("version", 3), ("state.sector", 1), ("state.player", [1, 2, 3]),
                      ("state.reached", False), ("state.world.generation", 99),
                      ("state.world.visitedCells", 0), ("state.world.actor.identity", 77),
                      ("state.world.actor.cell", 2), ("state.world.actor.speed", 0),
                      ("state.world.actor.appearance", 1), ("state.world.actor.crossings", 0)):
        value = payload(good)
        obj = value
        for key in path.split(".")[:-1]:
            obj = obj[key]
        obj[path.split(".")[-1]] = bad
        latest.write_bytes(rewrap(good, json.dumps(value, sort_keys=True, separators=(",", ":")).encode()))
        refuse("restore")
        if path == "version":
            refuse("migrate")
    for data in (good[8:-33], b'{"version":2,' + good[9:-32], b'{"secret":"PRIVATE-MARKER",' + good[9:-32],
                 good[8:-32].ljust(513)):
        latest.write_bytes(rewrap(good, data))
        refuse("restore")
        refuse("migrate")
    for damaged in (good[:-1], good[:-1] + bytes([good[-1] ^ 1])):
        latest.write_bytes(damaged)
        restore(saved[:2])
    prior.write_bytes(original[prior.name][:12])
    refuse("restore")
    for name, data in original.items():
        (slot / name).write_bytes(data)
    restore(saved[2:])

    # Independently created V1 directory. An interrupted atomic migration
    # leaves both existing generations and only the known staging file.
    root = root / "legacy"
    root.mkdir()
    slot = root / "aegis-route-disposable"
    prior, latest = slot / "checkpoint-1", slot / "checkpoint-0"
    pending = slot / "checkpoint.pending"
    legacy = run("--record-slot")
    old = files()
    require(set(old) == {prior.name, latest.name}, "legacy files")
    verify_legacy_bytes(old[prior.name], legacy[0][0])
    verify_legacy_bytes(old[latest.name], legacy[1][0])
    # Historical encoders could emit any key order. Preserve the actual
    # shuffled bytes through interruption, migration and recovery.
    reordered = dict(reversed(list(legacy[1][0].items())))
    source = rewrap(old[latest.name], json.dumps(reordered, separators=(",", ":")).encode())
    require(source != old[latest.name] and payload(source) == legacy[1][0], "legacy state")
    latest.write_bytes(source)
    old = files()
    latest.write_bytes(source[:-1])
    restore(saved[:2], version=1)
    for prefix in (b'{"tick":16,', b'{"future":"PRIVATE-MARKER",'):
        latest.write_bytes(rewrap(source, prefix + source[9:-32]))
        refuse("migrate")
        refuse("restore")
    latest.write_bytes(source)
    direct = run("restore", version=1)
    require(direct == control[2:4] and direct[0][1] == legacy[1][1] and files() == old, "legacy replay")
    run("interrupt", status=73)
    staged = files()
    require(staged.keys() == old.keys() | {pending.name} and all(staged[n] == old[n] for n in old),
            "interrupted publish changed committed data")
    restore(direct, 1)
    run("migrate", version=1)
    latest_v2 = prior.read_bytes()
    require(not pending.exists() and latest_v2 == staged[pending.name] and latest.read_bytes() == source
            and int.from_bytes(latest_v2[:8], "big") == 3
            and payload(latest_v2) == dict(version=2, state=direct[0][0]), "migration bytes")
    restore(direct)
    prior.write_bytes(latest_v2[:-1])
    restore(direct, 1)
    run("migrate", version=1)
    require(prior.read_bytes() == latest_v2, "repeat migration bytes changed")
    restore(direct)
    peak = resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss
    require(0 < peak < 512 * 1024**2, "child RSS ceiling")
    print(json.dumps(dict(calls=calls, peakChildRSS=peak, storage=reads, intervals=intervals,
                          saved=saved, migrated=direct, committedBytes=sum(map(len, original.values())),
                          interruptedBytes=sum(map(len, staged.values())), processes=sorted(pids)),
                     sort_keys=True))


if __name__ == "__main__":
    require(len(sys.argv) >= 2 and sys.argv[2:] in ([], ["--autosave"], ["--autosave", "--preview"], ["--world"]),
            "unexpected arguments")
    with tempfile.TemporaryDirectory(prefix="aegis-route-") as directory:
        if sys.argv[2:] == ["--world"]:
            verify_world(Path(sys.argv[1]).resolve(), Path(directory))
        else:
            verify(Path(sys.argv[1]).resolve(), Path(directory), "--autosave" in sys.argv[2:], "--preview" in sys.argv[2:])
