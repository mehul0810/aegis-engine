#!/usr/bin/env python3
"""Exercise pristine verification, signed relocation and recovery for both recipes."""
import argparse
import copy
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

from clean_room_package import STAGES, validate_report, validate_render_report, verify_preview_pixels

CREATE = Path(__file__).resolve().with_name("create-clean-room-game.py")


def check(condition, message):
    if not condition:
        raise SystemExit(message)


def render_check(binary, cwd, control, previews):
    def run(*args):
        return subprocess.run([binary, *args], cwd=cwd, env={"PATH": os.defpath},
                              timeout=30, capture_output=True)

    def report():
        process = run("--play-render-check")
        process.check_returncode()
        data = validate_render_report(process.stdout, control)
        return data["pixelsSHA256"], data["strideCheck"]

    hashes, gait = report()
    check(previews["restartMatched"] is True and previews["render"]["route"] == control
          and previews["render"]["pixelsSHA256"] == hashes and previews["render"]["strideCheck"] == gait,
          "Second relocation changed the preview evidence")
    files = {path.name: hashlib.sha256(path.read_bytes()).hexdigest() for path in (cwd / "previews").iterdir()}
    check(files == previews["pngSHA256"] and set(files) == {stage + ".png" for stage in STAGES},
          "Published image inventory mismatch")
    swapped = dict(hashes, approach=hashes["driving"], driving=hashes["approach"])
    try:
        verify_preview_pixels(cwd / "previews", swapped)
    except ValueError as error:
        check(str(error) == "package.preview_pixels_mismatch", "Unexpected rejection of swapped stages")
    else:
        raise SystemExit("Accepted swapped preview stages")
    verify_preview_pixels(cwd / "previews", hashes)
    for path, value in [
        (("scope",), "presented"), (("resetMatched",), 1), (("width",), 640.0),
        (("route", "owner"), 2.0), (("route", "deliveries"), True),
        (("pixelsSHA256", "handoff"), hashes["approach"]),
        (("pixelsSHA256", "delivered"), "0"), (("strideCheck", "plantedDriftMeters"), 0.003),
        (("strideCheck", "arms", "minimumArmPixels"), 39),
        (("strideCheck", "arms", "minimumDigitTravelMeters"), float("inf")),
    ]:
        bad = copy.deepcopy(previews["render"])
        target = bad
        for key in path[:-1]:
            target = target[key]
        target[path[-1]] = value
        try:
            validate_render_report(json.dumps(bad), control)
        except ValueError:
            continue
        raise SystemExit(f"Accepted inconsistent render field {path}")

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


def check_vehicle_package(app, output, receipt, regional):
    [mesh] = (app / "Contents/Resources").rglob("vehicle.mesh")
    original = mesh.read_bytes()
    report = regional("--inspect-vehicle")
    check(report == receipt["vehicle"] and report["sha256"] == hashlib.sha256(original).hexdigest()
          and report["sourceBytes"] == len(original) and report["vertices"] == 3
          and report["triangles"] == 1, "Incorrect packaged vehicle inventory")
    # Substitute a different, still valid mesh. Parsing alone must not authorize a save.
    other = json.loads(original)
    other["linearColor"] = [1, 0, 0]
    mesh.write_bytes(json.dumps(other).encode())
    denied = subprocess.run([app / "Contents/MacOS/CleanRoomGame", "--save", "Denied"],
                            cwd=output, env={"PATH": os.defpath}, timeout=5, capture_output=True)
    check(denied.returncode == 1 and not denied.stdout
          and json.loads(denied.stderr) == {"status": "failed", "code": "resources"}
          and not (output / "Denied").exists(), "Changed vehicle reached save creation")
    mesh.write_bytes(original)
    check(regional("--inspect-vehicle") == report, "Vehicle restoration failed")


def exercise(root, cli, spec, require_metal, engine_revision=None):
    def invoke(*args, error=None):
        command = [sys.executable, "-B", CREATE, "Project", "--scene-cli", cli,
                   "--recipe", json.dumps(spec), *args]
        if engine_revision is not None:
            command.extend(["--engine-revision", engine_revision])
        # Let each of the six render subprocesses and the PNG reader enforce
        # its own deadline and clean up its process group before the outer cap.
        timeout = 800 if "--with-previews" in args else 540
        child = subprocess.run(command, cwd=root, stdout=subprocess.PIPE, timeout=timeout)
        report = json.loads(child.stdout)
        if error:
            check(child.returncode == 1 and report["code"].startswith(error), str(report))
        else:
            check(child.returncode == 0, str(report))
        return report

    invoke("--with-previews", error="previews.require_regional_package")
    if spec["schemaVersion"] == 1:
        invoke("--package", "Build", "--with-previews", error="previews.require_regional_package")
    created = invoke()
    check(created.pop("status") == "created", "Project generation failed")
    if engine_revision is not None:
        check(created["pins"]["aegis-engine"] == engine_revision, "Requested pin was ignored")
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
    preview = require_metal and spec["schemaVersion"] == 2
    receipt = invoke("--package", "Build", *(["--with-previews"] if preview else []))
    check(("previews" in receipt) == preview and (output / "previews").exists() == preview,
          "Unexpected preview mode")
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
        def regional(*args):
            result = subprocess.run([binary, *args], cwd=output, env={"PATH": os.defpath},
                                    timeout=5, capture_output=True, check=True)
            return json.loads(result.stdout)
        if "vehicleSHA256" in spec:
            check_vehicle_package(moved, output, receipt, regional)
            subprocess.run(verify, check=True, timeout=10)
        else:
            check("vehicle" not in receipt, "Default vehicle unexpectedly changed")
        saved = regional("--save", "Trip")
        slot = output / "Trip"
        before = {path.name: path.read_bytes() for path in slot.iterdir()}
        resumed = regional("--play-resume-check", "Trip")
        check(all(type(resumed.get(key)) is int for key in ("initialTick", "finalTick", "owner", "deliveries"))
              and type(resumed.get("fallback")) is bool, "Invalid native-resume report types")
        check(resumed == {"status": "verified", "scope": "offscreen-state-only",
                          "initialTick": saved["steps"], "finalTick": full["steps"],
                          "owner": 2, "deliveries": 1, "fallback": False},
              "Relocated native-resume state diverged")
        check(before == {path.name: path.read_bytes() for path in slot.iterdir()},
              "Relocated resume modified the save")
        live = regional("--live-save-check", "Trip", "Live")
        live_slot = output / "Live"
        live_before = {path.name: path.read_bytes() for path in live_slot.iterdir()}
        first = regional("--live-single-check", "Trip", "First")
        check(live.get("scope") == "headless-state-only" and live.get("status") == "verified"
              and type(live.get("tick")) is int and live["tick"] > saved["steps"]
              and set(live_before) == {"checkpoint-0", "checkpoint-1"} and live["tick"] >= first["tick"] + 10
              and regional("--live-inspect", "Trip", "Live") == live,
              "Relocated live save or fresh-process restore diverged")
        check(live_before == {path.name: path.read_bytes() for path in live_slot.iterdir()}
              and before == {path.name: path.read_bytes() for path in slot.iterdir()},
              "Relocated live inspection modified a checkpoint")
        (live_slot / "checkpoint-0").write_bytes(live_before["checkpoint-0"][:-1])
        check(regional("--live-inspect", "Trip", "Live") == first
              and (live_slot / "checkpoint-0").read_bytes() == live_before["checkpoint-0"][:-1],
              "Relocated live fallback did not preserve the damaged generation")
        (live_slot / "checkpoint-0").write_bytes(live_before["checkpoint-0"])
        check(regional("--live-inspect", "Trip", "Live") == live, "Relocated live repair failed")
        foot = regional("--live-foot-check", "Trip", "Foot")
        foot_slot = output / "Foot"
        foot_before = {path.name: path.read_bytes() for path in foot_slot.iterdir()}
        check(set(foot_before) == {"checkpoint-0", "checkpoint-1"} and foot.get("gaitEighths", 0) > 0
              and regional("--live-inspect", "Trip", "Foot") == foot, "Relocated on-foot restore diverged")
        (foot_slot / "checkpoint-0").write_bytes(foot_before["checkpoint-0"][:-1])
        older_foot = regional("--live-inspect", "Trip", "Foot")
        check(older_foot["tick"] < foot["tick"] and older_foot.get("gaitEighths") == 5,
              "Relocated on-foot fallback diverged")
        check((foot_slot / "checkpoint-0").read_bytes() == foot_before["checkpoint-0"][:-1],
              "Relocated on-foot fallback changed the damaged generation")
        (slot / "checkpoint-0").write_bytes(before["checkpoint-0"][:-1])
        corrupted = {path.name: path.read_bytes() for path in slot.iterdir()}
        fallback = regional("--play-resume-check", "Trip")
        check(type(fallback.get("fallback")) is bool and fallback == dict(resumed, fallback=True),
              "Relocated native resume did not recover the older generation")
        check(corrupted == {path.name: path.read_bytes() for path in slot.iterdir()},
              "Relocated fallback modified the save")
        if require_metal:
            render_check(binary, output, full, receipt["previews"])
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
    parser.add_argument("--regional-revision", help="Run the regional package checks alone at this reviewed SHA")
    parser.add_argument("--vehicle-fixture", action="store_true",
                        help="Run the regional package checks with a diagnostic mesh and a substitution test")
    args = parser.parse_args()
    regional = dict(schemaVersion=2, goalZMeters=-20, handoffZMeters=-4)
    recipes = [regional]
    if not args.vehicle_fixture and args.regional_revision is None:
        recipes.insert(0, dict(schemaVersion=1, goalZMeters=-12))
    for recipe in recipes:
        with tempfile.TemporaryDirectory(prefix="AEGIS package ", dir="/private/tmp") as work:
            if args.vehicle_fixture:
                data = (CREATE.parents[1] / "Examples/SceneDocumentConsumer/mesh-9.json").read_bytes()
                (Path(work) / "vehicle.mesh").write_bytes(data)
                recipe["vehicleSHA256"] = hashlib.sha256(data).hexdigest()
            exercise(Path(work), args.scene_cli.resolve(), recipe, args.require_metal, args.regional_revision)
