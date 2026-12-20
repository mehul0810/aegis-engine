#!/usr/bin/env python3
"""Exercise the generated, pinned package from outside the engine checkout."""

import hashlib
import json
import os
from pathlib import Path
import resource
import runpy
import signal
import subprocess
import sys
import tempfile
import time


CREATE = Path(__file__).resolve().with_name("create-clean-room-game.py")
BRIEF = CREATE.parents[1] / "Examples/CleanRoomGame/Recipe/drive.json"
SCENE = "Sources/CleanRoomGame/scene.json"


def require(value, message):
    if not value:
        raise SystemExit(message)


def check_template_lock(root):
    checked = runpy.run_path(str(CREATE))["checked_pins"]
    copy = root / "Template"
    copy.mkdir()
    manifest = (BRIEF.parent / "Package.swift.in").read_bytes()
    lock = (BRIEF.parent / "Package.resolved.in").read_bytes()
    (copy / "Package.swift").write_bytes(manifest)
    path = copy / "Package.resolved"
    path.write_bytes(lock)
    pins = checked(copy)
    for change in (
        lock.replace(b"untoldengine", b"wrongowner"),
        lock.replace(b'"state" : {', b'"state" : {"branch":"main",', 1),
        lock.replace(b'"version" : 3', b'"version":2,"version" : 3'),
        lock.replace(pins["joltphysics"].encode(), b"1" * 40),
    ):
        require(change != lock, "Tamper control no longer targets a lock field")
        path.write_bytes(change)
        try:
            checked(copy)
        except ValueError:
            continue
        raise SystemExit("Unreviewed template lock accepted")
    path.write_bytes(lock)
    require(checked(copy) == pins, "Corrected template refused")


def run(root, cli):
    check_template_lock(root)

    def generate(name, spec, failure=None, tool=cli, verify=False):
        command = [sys.executable, CREATE, name, "--scene-cli", tool, "--recipe", spec]
        if verify:
            command.append("--verify")
        child = subprocess.run(command,
                               cwd=root, capture_output=True, timeout=10)
        report = json.loads(child.stdout)
        if failure:
            require(child.returncode == 1 and report.get("status") == "failed"
                    and report.get("code", "").startswith(failure), f"Unexpected rejection: {report}")
        else:
            expected = "verified" if verify else "created"
            require(child.returncode == 0 and report.get("status") == expected, f"Generation failed: {report}")
        return report

    brief = BRIEF.read_text()
    project = root / "Drive"
    started = time.monotonic()
    report = generate("Drive", brief)
    generation = time.monotonic() - started
    require(report == generate("Replay", brief), "Identical recipe returned different provenance")
    verified = dict(report, status="verified")
    require(verified == generate("Drive", brief, verify=True), "Pre-build verification changed provenance")
    files = {p.relative_to(project): p.read_bytes() for p in project.rglob("*") if p.is_file()}
    replay = root / "Replay"
    require(files == {p.relative_to(replay): p.read_bytes() for p in replay.rglob("*") if p.is_file()},
            "Replay changed generated source files")
    require(report["filesSHA256"] == {str(k): hashlib.sha256(v).hexdigest()
                                      for k, v in files.items() if str(k) != "provenance.json"},
            "Generated file hash mismatch")
    pins = report["pins"]
    require(pins == {"aegis-engine": "e9120d3af772dd4d349eb8b335482600d44eff26",
                     "joltphysics": "31563d34c249147beadee0eb61994dc3b65b57bf"},
            "Unexpected dependency pin")

    (root / "Other").mkdir()
    marker = root / "Other" / "keep"
    marker.write_text("unchanged")
    (root / "Link").symlink_to(root / "Other", target_is_directory=True)
    for leaf in ("Drive", "Other", "Link"):
        generate(leaf, brief, "destination.exists")
    for path in ("../escape", str(root.parent / "absolute"), "Link/escape", "."):
        generate(path, brief, "destination.expected")
    require(list(marker.parent.iterdir()) == [marker] and marker.read_text() == "unchanged",
            "Generator modified unrelated content")
    for raw in ('{"schemaVersion":1,"goalZMeters":-10,"goalZMeters":-11}',
                '{"schemaVersion":true,"goalZMeters":-10}', '{"schemaVersion":1,"goalZMeters":-8}',
                '{"schemaVersion":1,"goalZMeters":-23}', '{"schemaVersion":1,"goalZMeters":-12.5}',
                '{"schemaVersion":1,"goalZMeters":-12,"path":"../unsafe"}', brief + " " * 512):
        generate("Near", raw, "recipe.")
    generate("Near", "{", "invalid_json")
    generate("Near", brief, "scene.edit_v1_failed", "/usr/bin/false")
    require(all((project / k).read_bytes() == v for k, v in files.items()), "Original project changed")
    generate("Near", '{"schemaVersion":1,"goalZMeters":-12}')
    generate("Near", brief, "verification.changed_file", verify=True)
    generate("Link", brief, "verification.unreadable_or_unsafe_entry", verify=True)
    # Compare against trusted regeneration, even if a changed project
    # updates its own receipt. Never execute a submitted manifest.
    swift = replay / "Package.swift"
    changed = b"// unrelated project\n"
    swift.write_bytes(changed)
    receipt = json.loads((replay / "provenance.json").read_bytes())
    receipt["filesSHA256"]["Package.swift"] = hashlib.sha256(changed).hexdigest()
    (replay / "provenance.json").write_text(json.dumps(receipt))
    generate("Replay", brief, "verification.changed_file", verify=True)
    require(swift.read_bytes() == changed, "Verification overwrote changed input")
    for name in ("Package.swift", "provenance.json"):
        (replay / name).write_bytes(files[Path(name)])
    sources = replay / "Sources"
    sources.rename(root / "Hold")
    generate("Replay", brief, "verification.missing_entry", verify=True)
    sources.symlink_to(root / "Hold", target_is_directory=True)
    generate("Replay", brief, "verification.unreadable_or_unsafe_entry", verify=True)
    sources.unlink()
    os.mkfifo(sources)
    generate("Replay", brief, "verification.unreadable_or_unsafe_entry", verify=True)
    sources.unlink()
    (root / "Hold").rename(sources)
    alias = root / "Shared.swift"
    os.link(swift, alias)
    generate("Replay", brief, "verification.unreadable_or_unsafe_entry", verify=True)
    alias.unlink()
    require(verified == generate("Replay", brief, verify=True), "Hardlink recovery failed")
    swift.rename(alias)
    swift.symlink_to(alias)
    generate("Replay", brief, "verification.unreadable_or_unsafe_entry", verify=True)
    swift.unlink()
    alias.rename(swift)
    extra = (replay / SCENE).with_name("Unlisted.swift")
    extra.write_text("// extra source")
    generate("Replay", brief, "verification.unexpected_entry", verify=True)
    extra.unlink()
    require(verified == generate("Replay", brief, verify=True), "Pre-build recovery failed")

    # A replaced template leaf must fail immediately even if its target exists or blocks.
    read_file = runpy.run_path(str(CREATE))["read_file"]
    (root / "Alias").symlink_to(marker)
    os.mkfifo(root / "Pipe")
    for path in (root / "Alias", root / "Pipe"):
        signal.alarm(5)
        try:
            read_file(path)
        except (OSError, ValueError):
            continue
        finally:
            signal.alarm(0)
        raise SystemExit(f"Read unsafe template {path.name}")

    scene = project / SCENE
    subprocess.run([cli, "validate", scene, "--assets", project / "assets.json", "--format", "json"],
                   timeout=5, stdout=subprocess.DEVNULL, check=True)
    start = time.monotonic()
    subprocess.run(["swift", "build", "-c", "release", "-j", "2", "--force-resolved-versions",
                    "--product", "CleanRoomGame"], cwd=project, timeout=300, check=True)
    build = time.monotonic() - start
    require((project / "Package.resolved").read_bytes() == files[Path("Package.resolved")],
            "SwiftPM changed the lockfile")
    for dependency, revision in pins.items():
        checkout = project / ".build/checkouts" / ("JoltPhysics" if dependency == "joltphysics" else dependency)
        actual = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=checkout, timeout=5)
        require(actual.decode().strip() == revision, "Resolved dependency mismatch")

    binary = project / ".build/release/CleanRoomGame"

    def launch(goal=None):
        child = subprocess.run([binary], cwd=root, capture_output=True, timeout=5)
        if goal is None:
            require(child.returncode == 1 and not child.stdout and b"CLEAN_ROOM_GAME_ERROR:" in child.stderr,
                    "Invalid bundled input did not fail cleanly")
            return
        require(child.returncode == 0, f"Launch failed: {child.stderr!r}")
        result = json.loads(child.stdout)
        require(result["status"] == "completed" and result["steps"] == 417 and result["driving"] is True
                and result["goalReached"] is True and result["goalZMeters"] == goal
                and 57 < result["arrivalStep"] <= 417, f"Driving objective failed: {result}")
        return result

    original = launch(-20)
    # Alter only a disposable bundle. Require a fresh process to use the edited objective.
    [loaded] = binary.parent.glob("AuthoredDrive_CleanRoomGame.bundle/**/scene.json")
    mesh = loaded.with_name("mesh-9.json")
    before = loaded.read_bytes()
    mesh_bytes = mesh.read_bytes()
    loaded.write_bytes(b"{")
    launch()
    loaded.write_bytes(b" " * 4097)
    launch()
    loaded.write_bytes(before)
    mesh.write_bytes(b"{}")
    launch()
    mesh.write_bytes(mesh_bytes)
    require(launch(-20) == original, "Recovered route diverged")
    loaded.write_bytes((root / "Near" / SCENE).read_bytes())
    closer = launch(-12)
    require(closer["arrivalStep"] < original["arrivalStep"], "Edited goal did not affect simulation")
    # Sweep both inclusive boundaries and all intermediate integer goals.
    arrivals = []
    for distance in range(9, 23):
        name = f"Goal{distance}"
        generate(name, json.dumps({"schemaVersion": 1, "goalZMeters": -distance}))
        loaded.write_bytes((root / name / SCENE).read_bytes())
        arrivals.append(launch(-distance)["arrivalStep"])
    require(all(a < b for a, b in zip(arrivals, arrivals[1:])), "Non-increasing arrival ticks")
    loaded.write_bytes(before)
    require(launch(-20) == original, "Original goal did not survive the sweep")
    print(json.dumps({"pins": pins, "generationSeconds": generation, "buildSeconds": build,
                      "arrivalStepsByDistance": arrivals,
                      "peakChildRSSBytes": resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss,
                      "arrivalSteps": [original["arrivalStep"], closer["arrivalStep"]],
                      "scope": "engine_owned_headless_drive", "status": "passed"}))


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("Usage: python3 Scripts/test-clean-room-recipe.py <aegis-scene>")
    with tempfile.TemporaryDirectory(prefix="aegis-drive-", dir="/private/tmp") as temp:
        root = Path(temp) / "author"
        root.mkdir()
        run(root, Path(sys.argv[1]).resolve())
