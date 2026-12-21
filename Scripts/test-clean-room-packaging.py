#!/usr/bin/env python3
"""Exercise pristine verification, signed relocation and recovery for both recipes."""
import argparse
import hashlib
import json
import math
import os
import re
from pathlib import Path
import subprocess
import sys
import tempfile

from clean_room_package import validate_report

CREATE = Path(__file__).resolve().with_name("create-clean-room-game.py")


def check(condition, message):
    if not condition:
        raise SystemExit(message)


def render_check(binary, cwd, control):
    def run(*args):
        return subprocess.run([binary, *args], cwd=cwd, env={"PATH": os.defpath},
                              timeout=30, capture_output=True)

    def report():
        process = run("--play-render-check")
        process.check_returncode()
        data = json.loads(process.stdout)
        check(data["route"] == control and data["scope"] == "offscreen"
              and (data["width"], data["height"]) == (640, 360) and data["resetMatched"] is True,
              "Render route disagrees with gameplay")
        hashes = data["pixelsSHA256"]
        check(set(hashes) == {"approach", "driving", "handoff", "delivered"}
              and len(set(hashes.values())) == 4
              and all(re.fullmatch("[0-9a-f]{64}", value) for value in hashes.values()),
              "Missing or indistinguishable render checkpoints")
        gait = data["strideCheck"]
        check(type(gait["plantedDriftMeters"]) in (int, float)
              and type(gait["swingClearanceMeters"]) in (int, float)
              and type(gait["oppositePosePixels"]) is int
              and 0 <= gait["plantedDriftMeters"] <= 0.002 and 0.06 <= gait["swingClearanceMeters"] < 0.2
              and 100 <= gait["oppositePosePixels"] <= 640 * 360, "Invalid flat-road stride")
        arms = gait["arms"]
        for name in ("minimumWristTravelMeters", "minimumElbowRangeRadians", "maximumWristStepMeters",
                     "sleeveMarginMeters", "minimumDigitTravelMeters"):
            check(type(arms[name]) in (int, float) and math.isfinite(arms[name]), "Invalid arm measurement")
        check(arms["minimumWristTravelMeters"] >= 0.35 and arms["minimumElbowRangeRadians"] >= 0.25
              and 0 < arms["maximumWristStepMeters"] <= 0.15 and arms["sleeveMarginMeters"] >= 0.001
              and arms["minimumDigitTravelMeters"] >= 0.002
              and arms["jointCount"] == 25 and arms["vertexCount"] == 2080
              and type(arms["minimumArmPixels"]) is int and 40 <= arms["minimumArmPixels"] <= 640 * 360,
              "Invalid articulated stride")
        return hashes, gait

    hashes, gait = report()
    def capture(*args):
        cycle = run("--capture-cycle", *args)
        cycle.check_returncode()
        size = 640 * 360 * 4
        check(len(cycle.stdout) == 24 * size
              and len({hashlib.sha256(cycle.stdout[i:i+size]).digest()
                       for i in range(0, len(cycle.stdout), size)}) == 24, "Invalid fixed-camera cycle")
        return hashlib.sha256(cycle.stdout).hexdigest()

    check(capture() == capture("rear") == gait["arms"]["cycleSHA256"], "Rear cycle changed")
    views = {gait["arms"]["cycleSHA256"]}
    for view in ("front", "side", "hand"):
        digest = capture(view)
        check(digest not in views and digest == capture(view), "Missing or unstable inspection view")
        views.add(digest)
    for args in [("file",), ("front", "file")]:
        extra = run("--capture-cycle", *args)
        check(extra.returncode == 1 and not extra.stdout and json.loads(extra.stderr)["code"] == "usage",
              "Cycle capture accepted an output path")
    images = set()
    for stage in [*hashes, "stride-left", "stride-right"]:
        frame = run("--capture-stage", stage)
        frame.check_returncode()
        check(frame.stdout.startswith(b"\x89PNG\r\n\x1a\n")
              and frame.stdout[16:24] == bytes.fromhex("0000028000000168")
              and len(frame.stdout) <= 2_000_000, "Invalid PNG geometry")
        images.add(hashlib.sha256(frame.stdout).digest())
    check(len(images) == 6, "Captured stages repeated")
    bad = run("--capture-stage", "../invalid")
    check(bad.returncode == 1 and not bad.stdout and json.loads(bad.stderr)["code"] == "usage",
          "Unknown capture stage accepted")
    check(report() == (hashes, gait), "Restart changed rendered frames or stride")
    print(json.dumps({"offscreenPixelsSHA256": hashes, "strideCheck": gait}))


def exercise(root, cli, spec, require_metal):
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
        check(sum(path.endswith(".metal") for path in actual) == 11, "Missing shader resources")
        if require_metal:
            render_check(binary, output, full)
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
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("scene_cli", type=Path)
    parser.add_argument("--require-metal", action="store_true")
    args = parser.parse_args()
    for recipe in (dict(schemaVersion=1, goalZMeters=-12),
                   dict(schemaVersion=2, goalZMeters=-20, handoffZMeters=-4)):
        with tempfile.TemporaryDirectory(prefix="AEGIS package ", dir="/private/tmp") as work:
            exercise(Path(work), args.scene_cli.resolve(), recipe, args.require_metal)
