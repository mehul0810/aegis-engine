#!/usr/bin/env python3
"""Exercise pristine verification, signed relocation and recovery for both recipes."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

from clean_room_package import validate_report

CREATE = Path(__file__).resolve().with_name("create-clean-room-game.py")


def check(condition, message):
    if not condition:
        raise SystemExit(message)


def exercise(root, cli, spec):
    def invoke(*args, error=None):
        command = [sys.executable, "-B", CREATE, "Project", "--scene-cli", cli,
                   "--recipe", json.dumps(spec), *args]
        child = subprocess.run(command, cwd=root, stdout=subprocess.PIPE, timeout=540)
        report = json.loads(child.stdout)
        if error:
            check(child.returncode == 1 and report["code"].startswith(error), str(report))
        else:
            check(child.returncode == 0, str(report))
        return report

    created = invoke()
    check(created.pop("status") == "created", "Project generation failed")
    project = root / "Project"
    output = root / "Build"
    invoke("--package", "../Escape", error="destination.")
    output.symlink_to(project, target_is_directory=True)
    invoke("--package", "Build", error="destination.exists")
    check(output.is_symlink(), "Destination link changed")
    output.unlink()
    manifest = project / "Package.swift"
    original = manifest.read_bytes()
    manifest.write_bytes(original + b"\n// changed\n")
    invoke("--package", "Build", error="verification.changed_file")
    manifest.unlink()
    manifest.symlink_to("Package.resolved")
    invoke("--package", "Build", error="verification.unreadable_or_unsafe_entry")
    check(not output.exists() and not (project / ".build").exists(), "Rejected tree built or published")
    manifest.unlink()
    manifest.write_bytes(original)
    receipt = invoke("--package", "Build")
    check(receipt.pop("status") == "packaged" and receipt["inputs"] == created
          and receipt["minimumOS"] == "14.0" and receipt["architectures"]
          and receipt == json.loads((output / "receipt.json").read_bytes()), "Wrong package evidence")
    invoke("--package", "Build", error="destination.exists")
    check(invoke("--verify") == dict(created, status="verified"), "Submitted project modified")
    moved = root / "moved game.app"
    (output / "CleanRoomGame.app").rename(moved)
    actual = {str(p.relative_to(moved)): hashlib.sha256(p.read_bytes()).hexdigest()
              for p in moved.rglob("*") if p.is_file()}
    check(actual == receipt["appSHA256ByPath"], "App inventory mismatch")
    verify = ["/usr/bin/codesign", "--verify", "--strict", moved]
    subprocess.run(verify, check=True, timeout=10)
    binary = moved / "Contents/MacOS/CleanRoomGame"
    child = subprocess.run([binary], cwd=output, env={"PATH": os.defpath}, timeout=5,
                           capture_output=True, check=True)
    full = receipt["result"]
    check(json.loads(child.stdout) == full, "Second move changed gameplay")
    changes = [dict(schemaVersion=True), dict(steps=False), dict(goalZMeters=-1)]
    if spec["schemaVersion"] == 2:
        changes.extend([dict(deliveries=True), dict(vehicleZMeters=float("nan")),
                        dict(crossingStep=full["steps"]), dict(owner=False)])
    else:
        changes.extend([dict(driving=False), dict(arrivalStep=58)])
    invalid = [json.dumps(dict(full, **change)) for change in changes]
    invalid += [json.dumps({k: v for k, v in full.items() if k != key}) for key in full]
    invalid.append('{"steps":0,' + json.dumps(full)[1:])
    for raw in invalid:
        try:
            validate_report(raw, spec, "completed")
        except ValueError:
            continue
        raise SystemExit("Accepted inconsistent report: " + raw)
    [scene] = (moved / "Contents/Resources").rglob("scene.json")
    scene.write_bytes(b"{}")
    check(subprocess.run(verify, timeout=10, capture_output=True).returncode != 0, "Tamper undetected")
    child = subprocess.run([binary], cwd=output, env={"PATH": os.defpath}, timeout=5, capture_output=True)
    check(child.returncode == 1 and not child.stdout, "Changed scene accepted")
    print(json.dumps({key: receipt[key] for key in ("recipe", "buildSeconds", "packageAndCheckSeconds",
                                                   "maxChildRSSBytes", "architectures", "hostOS", "result")}))


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("Usage: python3 Scripts/test-clean-room-packaging.py <aegis-scene>")
    for recipe in (dict(schemaVersion=1, goalZMeters=-12),
                   dict(schemaVersion=2, goalZMeters=-20, handoffZMeters=-4)):
        with tempfile.TemporaryDirectory(prefix="AEGIS package ", dir="/private/tmp") as work:
            exercise(Path(work), Path(sys.argv[1]).resolve(), recipe)
