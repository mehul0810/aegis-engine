#!/usr/bin/env python3
"""Check the independent sample's headless inspection, gameplay and argument handling."""

import json
from pathlib import Path
import shutil
import subprocess
import tempfile
import sys


def check_checkpoint(executable, route):
    saved = subprocess.run([executable, "--checkpoint"], check=True, capture_output=True, timeout=5).stdout
    if json.loads(saved) != {"version": 1, "state": route["reached"]}:
        raise SystemExit("Checkpoint disagrees with the uninterrupted approach")

    def resume(data):
        return subprocess.run([executable, "--resume-check"], input=data, capture_output=True, timeout=5)

    def verify(data, before, after, changed):
        result = resume(data)
        result.check_returncode()
        report = json.loads(result.stdout)
        if (report["restored"] != before or report["afterAction"] != after
                or abs(report["restoredCameraOffset"] - before["offset"]) > 1e-5
                or report["snapshotChanged"] is not changed):
            raise SystemExit(f"Resume disagrees with the uninterrupted route: {report}")

    verify(saved.ljust(1024, b" "), route["reached"], route["completed"], True)
    # Keep this v1 input independent of the current writer.
    approach_v1 = b'{"version":1,"state":{"offset":2,"completed":false}}'
    verify(approach_v1, {"offset": 2, "completed": False}, {"offset": 2, "completed": True}, True)
    for state in [route["earlyAction"], route["completed"]]:
        verify(json.dumps({"version": 1, "state": state}).encode(), state, state, False)

    invalid = [
        (b"", b"1 to 1024 bytes"),
        (approach_v1.decode().encode("utf-16-le"), b"must be UTF-8 JSON"),
        (saved[:len(saved) // 2], b"PinnedScene:"),
        (b'{"version":2}', b"Unsupported panel checkpoint version 2"),
        (b'{"version":1,"state":{"offset":4,"completed":false}}', b"Invalid panel checkpoint state"),
        (b'{"version":1,"state":{"offset":0,"completed":true}}', b"Invalid panel checkpoint state"),
        (saved.ljust(1025, b" "), b"1 to 1024 bytes"),
    ]
    for data, message in invalid:
        result = resume(data)
        if result.returncode <= 0 or result.stdout or message not in result.stderr:
            raise SystemExit(f"Invalid checkpoint returned {result.returncode}: {result.stderr!r}")


def migrate(candidate, source):
    def convert(option, data):
        result = subprocess.run([candidate, option], input=data, capture_output=True, timeout=5, check=True)
        if not 1 <= len(result.stdout) <= 1024:
            raise SystemExit("Migration exceeded the checkpoint limit")
        return result.stdout

    state = json.loads(source)["state"]
    exported = convert("--export-v2", source)
    if json.loads(exported) != {"version": 2, "positionMeters": state["offset"],
                                "objective": "complete" if state["completed"] else "pending"}:
        raise SystemExit("Unexpected V2 transfer")
    restored = convert("--restore-v1", exported)
    if json.loads(restored) != json.loads(source):
        raise SystemExit("Migration changed checkpoint state")
    return restored


def check_upgrade(previous, candidate):
    if previous.samefile(candidate):
        raise SystemExit("Use distinct previous and candidate products")
    # Keep source state private to the two subprocesses and this checker.
    for writer, reader in ((previous, candidate), (candidate, previous)):
        saved = subprocess.run([writer, "--checkpoint"], timeout=5, capture_output=True, check=True).stdout
        if not 1 <= len(saved) <= 1024:
            raise SystemExit("Checkpoint outside the compatibility budget")
        payload = json.loads(saved)
        if payload.get("version") != 1 or payload["state"]["completed"] is not False:
            raise SystemExit("Expected the V1 approach checkpoint")
        restored = subprocess.run([reader, "--resume-check"], input=migrate(candidate, saved),
                                  timeout=5, capture_output=True, check=True)
        report = json.loads(restored.stdout)
        state = payload["state"]
        if (report["restored"] != state or abs(report["restoredCameraOffset"] - state["offset"]) > 1e-5
                or report["afterAction"] != dict(state, completed=True) or report["snapshotChanged"] is not True):
            raise SystemExit("Checkpoint changed during upgrade or rollback")
    print("V1 checkpoint upgrade and rollback passed.")


def check_candidate(previous, engine):
    # Keep both the checked-in pin and the checkout untouched.
    sample = Path(__file__).resolve().parents[1]
    manifest = (sample / "Package.swift").read_text()
    start = manifest.index('.package(url: "https://github.com/mehul0810/aegis-engine.git"')
    end = manifest.index(")", start) + 1
    with tempfile.TemporaryDirectory(prefix="panel-compat-") as directory:
        root = Path(directory)
        (root / "engine").symlink_to(engine.resolve(strict=True), target_is_directory=True)
        replacement = '.package(name: "aegis-engine", path: "engine")'
        (root / "Package.swift").write_text(manifest[:start] + replacement + manifest[end:])
        for name in ("Sources", "Tests"):
            shutil.copytree(sample / name, root / name)
        subprocess.run(["swift", "build", "-c", "release", "-j", "2"], cwd=root, check=True, timeout=600)
        candidate = root / ".build/release/PinnedScene"
        subprocess.run([sys.executable, str(Path(__file__).resolve()), str(candidate),
                        "--previous", str(previous)], check=True, timeout=120)


def main():
    if len(sys.argv) != 2 and not (len(sys.argv) == 4 and sys.argv[2] in ("--previous", "--candidate")):
        raise SystemExit("usage: check.py /path/to/PinnedScene [--previous OLD | --candidate ENGINE]")
    executable = Path(sys.argv[1]).resolve(strict=True)
    good = subprocess.run([str(executable), "--inspect"], check=True, capture_output=True, text=True, timeout=5)
    report = json.loads(good.stdout)
    expected = {"schemaVersion": 1, "registeredMeshes": 2, "placedMeshes": 2, "logicalMeshBytes": 584}
    if report != expected:
        raise SystemExit(f"Unexpected bundled scene report: {report}")
    play = subprocess.run([str(executable), "--play-check"], check=True, capture_output=True, text=True, timeout=5)
    route = json.loads(play.stdout)
    start = {"completed": False, "offset": 0}
    if route["earlyAction"] != start or route["reset"] != start or not route["resetRestoresSnapshot"]:
        raise SystemExit(f"Action guard or reset failed: {route}")
    if (abs(route["reached"]["offset"] - 2) > 1e-5 or route["reached"]["completed"]
            or not route["completed"]["completed"] or not route["completedChangesSnapshot"]
            or route["completed"]["offset"] != route["reached"]["offset"]):
        raise SystemExit(f"Movement or completion failed: {route}")
    expected_controls = ["A / ←  Move left", "D / →  Move right", "E  Interact", "R  Reset"]
    overlays = [route["initialOverlay"], route["nearbyOverlay"], route["completedOverlay"], route["resetOverlay"]]
    expected_status = ["In progress", "Ready to interact", "✓ Complete", "In progress"]
    for overlay, status in zip(overlays, expected_status):
        if overlay["status"] != status or overlay["controls"] != expected_controls:
            raise SystemExit(f"Objective overlay state or current controls are incorrect: {overlay}")
        if status not in overlay["accessibilityLabel"]:
            raise SystemExit(f"Objective status is missing from its accessible label: {overlay}")
    if ("Marker nearby" not in overlays[1]["detail"]
            or "Objective complete" not in overlays[2]["detail"]
            or "Press R" not in overlays[2]["detail"]):
        raise SystemExit(f"Objective overlay does not explain interaction, completion and reset: {overlays}")
    layout = json.loads(subprocess.run([str(executable), "--overlay-layout-check"], check=True,
                                      capture_output=True, text=True, timeout=5).stdout)
    if (layout["accessibilityElement"] is not True or layout["accessibilityGroup"] is not True
            or layout["accessibilityChildren"] != 7
            or not layout["accessibilityLabel"] or layout["minimumTextContrastRatio"] < 4.5
            or len(layout["frames"]) != 3):
        raise SystemExit(f"Objective overlay semantics, contrast or resize constraints failed: {layout}")
    for frame in layout["frames"]:
        if frame["leftMargin"] < 17.9 or frame["topMargin"] < 17.9 or frame["rightMargin"] < 17.9:
            raise SystemExit(f"Objective overlay escaped its host margins during resize: {layout}")
    check_checkpoint(executable, route)
    for malformed in [b'{"version":1}', b'{"version":2}', b"x"*1025,
                      b'{"version":2,"positionMeters":0,"objective":"complete"}',
                      b'{"version":2,"positionMeters":2,"objective":"unknown"}']:
        rejected = subprocess.run([executable, "--restore-v1"], input=malformed, capture_output=True, timeout=5)
        if rejected.returncode <= 0 or rejected.stdout:
            raise SystemExit("Invalid V2 transfer was accepted")
    for offset, done in [(-3, False), (3, False), (2, True), (2, False)]:
        migrate(executable, json.dumps({"version": 1, "state": {"offset": offset, "completed": done}}).encode())
    if len(sys.argv) == 4 and sys.argv[2] == "--candidate":
        check_candidate(executable, Path(sys.argv[3]))
    elif len(sys.argv) == 4:
        check_upgrade(Path(sys.argv[3]).resolve(strict=True), executable)
    bad = subprocess.run([str(executable), "--unknown"], capture_output=True, text=True, timeout=5)
    if bad.returncode == 0 or "Usage: PinnedScene" not in bad.stderr:
        raise SystemExit("Unknown argument did not fail with usage")
    print("Pinned scene inspection, objective state and accessible overlay, resize constraints, checkpoint and argument checks passed.")


if __name__ == "__main__":
    main()
