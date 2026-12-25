#!/usr/bin/env python3
"""Exercise the generated, pinned package from outside the engine checkout."""

import hashlib
import json
import os
from pathlib import Path
import resource
import runpy
import signal
import struct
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


def check_resume_types(value):
    require(type(value) is dict and all(type(value.get(key)) is int for key in
            ("initialTick", "finalTick", "owner", "deliveries")) and type(value.get("fallback")) is bool,
            "Native resume report has invalid value types")


def check_template_lock(root, regional=False):
    checked = runpy.run_path(str(CREATE))["checked_pins"]
    template = BRIEF.parent / "Regional" if regional else BRIEF.parent
    copy = root / ("RegionalTemplate" if regional else "Template")
    copy.mkdir()
    manifest = (template / "Package.swift.in").read_bytes()
    lock = (template / "Package.resolved.in").read_bytes()
    (copy / "Package.swift").write_bytes(manifest)
    path = copy / "Package.resolved"
    path.write_bytes(lock)
    pins = checked(copy, regional=regional)
    for change in (
        lock.replace(b"untoldengine", b"wrongowner"),
        lock.replace(b'"state" : {', b'"state" : {"branch":"main",', 1),
        lock.replace(b'"version" : 3', b'"version":2,"version" : 3'),
        lock.replace(pins["joltphysics"].encode(), b"1" * 40),
    ):
        require(change != lock, "Tamper control no longer targets a lock field")
        path.write_bytes(change)
        try:
            checked(copy, regional=regional)
        except ValueError:
            continue
        raise SystemExit("Unreviewed template lock accepted")
    path.write_bytes(lock)
    require(checked(copy, regional=regional) == pins, "Corrected template refused")


def build_package(project, cli, pins):
    lock = (project / "Package.resolved").read_bytes()
    scene = project / SCENE
    subprocess.run([cli, "validate", scene, "--assets", project / "assets.json", "--format", "json"],
                   timeout=5, stdout=subprocess.DEVNULL, check=True)
    start = time.monotonic()
    subprocess.run(["swift", "build", "-c", "release", "-j", "2", "--force-resolved-versions",
                    "--product", "CleanRoomGame"], cwd=project, timeout=300, check=True)
    build = time.monotonic() - start
    require((project / "Package.resolved").read_bytes() == lock,
            "SwiftPM changed the lockfile")
    for dependency, revision in pins.items():
        checkout = project / ".build/checkouts" / ("JoltPhysics" if dependency == "joltphysics" else dependency)
        actual = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=checkout, timeout=5)
        require(actual.decode().strip() == revision, "Resolved dependency mismatch")
    return build


def regional_route(root, cli, generate):
    brief = (BRIEF.parent / "Regional/drive.json").read_text()
    for bad in (0, -6, False, -2.5, None, "-4"):
        generate("Invalid", json.dumps(dict(json.loads(brief), handoffZMeters=bad)), "recipe.")
    generate("Invalid", '{"schemaVersion":2,"goalZMeters":-20}', "recipe.")
    generate("Invalid", '{"schemaVersion":1,"goalZMeters":-20,"handoffZMeters":-2}',
             "recipe.expected_schemaVersion_1_and_goalZMeters")
    generate("Invalid", '{"schemaVersion":2,"goalZMeters":-20,"handoffZMeters":-2,"handoffZMeters":-3}',
             "recipe.duplicate_key")
    project = root / "Courier"
    report = generate("Courier", brief)
    require(report == generate("CourierCopy", brief), "Regional source provenance changed")
    pins = report["pins"]
    require(pins == {"aegis-engine": "d554379039a222f4429949230b4bb9e9de28da8e",
                     "joltphysics": "31563d34c249147beadee0eb61994dc3b65b57bf"},
            "Unexpected regional pin")
    for leaf in ("Package.swift", "Package.resolved", "Sources/CleanRoomGame/handoff.txt",
                 "Sources/CleanRoomGame/Actors.swift", "Sources/CleanRoomGame/ResumeState.swift", "Sources/CleanRoomGame/LiveSave.swift", "Sources/CleanRoomGame/LiveTools.swift", "Sources/CleanRoomGame/FootTools.swift", "Sources/CleanRoomGame/CourierMotion.swift",
                 "Sources/CleanRoomGame/CourierArms.swift", "Sources/CleanRoomGame/CourierFigure.swift"):
        path = project / leaf
        data = path.read_bytes()
        path.write_bytes(data + b" ")
        generate("Courier", brief, "verification.changed_file", verify=True)
        path.write_bytes(data)
    require(generate("Courier", brief, verify=True) == dict(report, status="verified"),
            "Regional verification mismatch")
    seconds = build_package(project, cli, pins)
    binary = project / ".build/release/CleanRoomGame"

    def launch(*args, error=None):
        child = subprocess.run([binary, *args], cwd=root, capture_output=True, timeout=5)
        if error:
            require(child.returncode == 1 and not child.stdout and
                    json.loads(child.stderr) == {"status": "failed", "code": error},
                    f"Unexpected diagnostic for {args}")
            return
        require(child.returncode == 0 and not child.stderr, f"Failed regional invocation: {args}")
        return json.loads(child.stdout)

    ready = launch("--inspect")
    require(ready["status"] == "ready" and ready["steps"] == 0, "Inspection advanced the route")
    full = launch()
    require(full["status"] == "completed" and full["deliveries"] == 1 and full["owner"] == 2
            and full["goalZMeters"] == -20 and abs(full["vehicleZMeters"] + 20) < 3
            and 46 < full["crossingStep"] < full["steps"] <= 417 and not full["fallback"],
            "Regional route did not deliver")
    launch("--save", "../Escape", error="usage")
    launch("--resume", "Absent", error="checkpoint")
    saved = launch("--save", "Trip")
    require(saved["status"] == "saved" and saved["steps"] == full["crossingStep"]
            and saved["deliveries"] == 0 and saved["vehicleZMeters"] <= -4,
            "Save did not stop at handoff")
    trip = root / "Trip"
    files = {p: p.read_bytes() for p in trip.iterdir()}
    require(len(files) == 2, "Expected two generations")
    require(launch("--inspect-save", "Trip") == saved, "Inspection advanced the crossing")
    launch("--save", "Trip", error="checkpoint")
    (root / "TripLink").symlink_to(trip, target_is_directory=True)
    launch("--resume", "TripLink", error="checkpoint")
    launch("--finish", "TripLink", error="checkpoint")
    launch("--play-resume", "TripLink", error="checkpoint")
    require(launch("--resume", "Trip") == full, "Resume diverged from uninterrupted play")
    live = launch("--play-resume-check", "Trip")
    check_resume_types(live)
    for invalid in (dict(live, deliveries=True), dict(live, fallback=0)):
        try:
            check_resume_types(invalid)
        except SystemExit:
            continue
        raise SystemExit("Native resume type control accepted an invalid value")
    require(live == {"status": "verified", "scope": "offscreen-state-only",
                     "initialTick": saved["steps"], "finalTick": full["steps"],
                     "owner": 2, "deliveries": 1, "fallback": False},
            "Native resume state diverged from the scripted route")
    require(files == {p: p.read_bytes() for p in trip.iterdir()}, "Restore modified a checkpoint")
    launch("--live-save-check", "Trip", "Trip", error="usage")
    launch("--live-save-check", "Trip", "../Escape", error="usage")
    launch("--live-no-steer-check", "Trip", "NoSteer", error="route")
    require(not list((root / "NoSteer").iterdir()), "No-steering control published a checkpoint")
    first = launch("--live-single-check", "Trip", "First")
    live_save = launch("--live-save-check", "Trip", "Live")
    require(live_save["scope"] == "headless-state-only" and live_save["status"] == "verified"
            and live_save["sourceTick"] == saved["steps"] and live_save["tick"] > saved["steps"]
            and live_save["heading"] >= 0.02 and live_save["owner"] == 2 and live_save["deliveries"] == 0,
            "Live save did not capture the steered district state")
    live_slot = root / "Live"
    live_files = {p: p.read_bytes() for p in live_slot.iterdir()}
    require(len(live_files) == 2 and live_save["tick"] >= first["tick"] + 10
            and (live_slot / "checkpoint-1").read_bytes() == (root / "First/checkpoint-1").read_bytes()
            and launch("--live-inspect", "Trip", "Live") == live_save,
            "Fresh-process live restore diverged")
    require(live_files == {p: p.read_bytes() for p in live_slot.iterdir()}, "Live restore modified the checkpoint")
    late = launch("--live-late-check", "Trip", "Late")
    require(late["tick"] == full["steps"] - 1 and launch("--live-inspect", "Trip", "Late") == late,
            "Late live checkpoint failed its next-tick delivery check")
    failed = launch("--live-fail-second-check", "Trip", "Failed")
    require(failed == first and (root / "Failed/checkpoint.pending").is_dir()
            and (root / "Failed/checkpoint-1").read_bytes() == (root / "First/checkpoint-1").read_bytes()
            and not (root / "Failed/checkpoint-0").exists(), "Failed second publication lost the first")
    launch("--live-save-check", "Trip", "Live", error="checkpoint")
    launch("--resume", "Live", error="mismatch")
    launch("--live-inspect", "Live", "Trip", error="mismatch")
    launch("--save", "OtherScript")
    launch("--live-inspect", "Trip", "OtherScript", error="mismatch")
    (root / "LiveLink").symlink_to(live_slot, target_is_directory=True)
    launch("--live-inspect", "Trip", "LiveLink", error="checkpoint")
    live_file = live_slot / "checkpoint-0"
    live_raw = live_files[live_file]
    for change in ("source", "tick", "goal"):
        body = bytearray(live_raw[:-32])
        if change == "source": body[-161] ^= 1
        elif change == "tick": body[-65] ^= 1
        else:
            body[-20:-16] = struct.pack(">f", 0)
            body[-16:-12] = struct.pack(">f", -20)
        damaged = body + hashlib.sha256(body).digest()
        live_file.write_bytes(damaged)
        launch("--live-inspect", "Trip", "Live", error="mismatch")
        require(live_file.read_bytes() == damaged, "Rejected live save was modified")
    live_file.write_bytes(live_raw)
    require(launch("--live-inspect", "Trip", "Live") == live_save, "Valid live save failed after rejection")
    live_file.write_bytes(live_raw[:-1])
    require(launch("--live-inspect", "Trip", "Live") == first, "Truncated newest did not recover first")
    require(live_file.read_bytes() == live_raw[:-1], "Truncated live save was modified")
    older = live_slot / "checkpoint-1"
    older_raw = live_files[older]
    older.write_bytes(older_raw[:-1])
    launch("--live-inspect", "Trip", "Live", error="checkpoint")
    require(older.read_bytes() == older_raw[:-1], "Rejected older save was modified")
    older.write_bytes(older_raw)
    live_file.write_bytes(live_raw)
    require(launch("--live-inspect", "Trip", "Live") == live_save, "Live save did not recover after repair")
    require(files == {p: p.read_bytes() for p in trip.iterdir()}, "Live workflow modified the source")
    foot = launch("--live-foot-check", "Trip", "Foot")
    foot_slot = root / "Foot"
    foot_files = {p.name: p.read_bytes() for p in foot_slot.iterdir()}
    require(set(foot_files) == {"checkpoint-0", "checkpoint-1"} and foot["gaitEighths"] > 0
            and 0 <= foot["gaitPhase"] < 1 and launch("--live-inspect", "Trip", "Foot") == foot,
            "On-foot checkpoint or restored gait diverged")
    foot_latest = foot_slot / "checkpoint-0"
    for change in ("nan", "negative_zero", "one", "weight", "zero_weight", "mode", "district", "overlap"):
        body = bytearray(foot_files["checkpoint-0"][:-32])
        if change in ("nan", "negative_zero", "one"):
            body[-5:-1] = {"nan": bytes.fromhex("7fc00000"), "negative_zero": bytes.fromhex("80000000"),
                            "one": struct.pack(">f", 1)}[change]
        elif change == "weight": body[-1] = 9
        elif change == "zero_weight": body[-1] = 0
        elif change == "mode": body[-9] = 1
        elif change == "district": body[-33:-29] = struct.pack(">f", 0)
        else:
            body[-37:-33] = body[-25:-21]
            body[-33:-29] = body[-21:-17]
        damaged = body + hashlib.sha256(body).digest()
        foot_latest.write_bytes(damaged)
        launch("--live-inspect", "Trip", "Foot", error="mismatch")
        require(foot_latest.read_bytes() == damaged, "Rejected on-foot checkpoint was modified")
    foot_latest.write_bytes(foot_files["checkpoint-0"][:-1])
    older_foot = launch("--live-inspect", "Trip", "Foot")
    require(older_foot["tick"] < foot["tick"] and older_foot["gaitEighths"] == 5,
            "On-foot fallback did not restore the first gait")
    foot_latest.write_bytes(foot_files["checkpoint-0"])
    require(launch("--live-inspect", "Trip", "Foot") == foot, "On-foot recovery failed")
    require(files == {p: p.read_bytes() for p in trip.iterdir()}, "On-foot workflow modified the source")
    latest = trip / "checkpoint-0"
    # Recreate the exact page-only generations written by the e0924c0 generator.
    legacy = root / "Legacy"
    legacy.mkdir()
    old_hashes = {"checkpoint-0": "a32c56e9d83dcef9626b1806de2d978e1288527b7717e73b26c32de9e5e7e181",
                  "checkpoint-1": "d5576b470ba287c1d41813606581b1170a965c240f30c5a76d9dd4c2cf4631a7"}
    for path, raw in files.items():
        require(raw[8:16] == b"AEGGRP02" and raw[-120:-112] == b"AEGSTR01", "Missing simulation state")
        body = raw[:8] + b"AEGGRP01" + raw[16:-120]
        old = body + hashlib.sha256(body).digest()
        require(hashlib.sha256(old).hexdigest() == old_hashes[path.name], "Legacy fixture drift")
        (legacy / path.name).write_bytes(old)
    require(launch("--play-resume-check", "Legacy") == live, "Legacy native resume diverged")
    require(launch("--resume", "Legacy") == full and launch("--finish", "Legacy") == full
            and launch("--inspect-save", "Legacy") == full, "Legacy migration failed")
    # Intact checksum but wrong content, tick, or invalid simulation flags must fail closed.
    for offset in (15, 23, 84, 80, 87):
        body = bytearray(files[latest][:-32])
        if offset == 80:
            body[-8:-4] = bytes.fromhex("41200000")  # 10 m/s is legal but unreachable here
        else:
            body[-88 + offset] ^= 1
        bad = body + hashlib.sha256(body).digest()
        latest.write_bytes(bad)
        launch("--finish", "Trip", error="mismatch")
        require(latest.read_bytes() == bad, "Rejected save was overwritten")
    # A crossing just inside tolerance can diverge during the remaining drive.
    body = bytearray(files[latest][:-32])
    body[-8:-4] = bytes.fromhex("410807c8")  # Float(8.5019)
    drift = body + hashlib.sha256(body).digest()
    latest.write_bytes(drift)
    require(launch("--inspect-save", "Trip") == saved, "Drift control did not reach the suffix")
    for action in ("--resume", "--finish"):
        launch(action, "Trip", error="mismatch")
        require(latest.read_bytes() == drift, "Divergent suffix changed the crossing")
    launch("--play-resume", "Trip", error="mismatch")
    launch("--play-resume-check", "Trip", error="mismatch")
    latest.write_bytes(files[latest][:-1])
    require(launch("--resume", "Trip") == dict(full, fallback=True), "Fallback diverged")
    recovered_live = launch("--play-resume-check", "Trip")
    check_resume_types(recovered_live)
    require(recovered_live == dict(live, fallback=True),
            "Native fallback state diverged")
    require(launch("--inspect-save", "Trip") == dict(saved, fallback=True, owner=1),
            "Inspection applied a transfer")
    require(latest.read_bytes() == files[latest][:-1], "Fallback silently wrote a repair")
    (trip / "checkpoint-1").write_bytes(b"?")
    launch("--resume", "Trip", error="checkpoint")
    for path, data in files.items():
        path.write_bytes(data)

    [marker] = binary.parent.glob("RegionalDrive_CleanRoomGame.bundle/**/handoff.txt")
    scene = marker.with_name("scene.json")
    original = scene.read_bytes()
    marker.unlink()
    marker.symlink_to(project / "Sources/CleanRoomGame/handoff.txt")
    launch(error="resources")
    marker.unlink()
    marker.write_bytes(b"-6")
    launch(error="resources")
    marker.write_bytes(b"-4\n")
    launch(error="resources")
    crossings = []
    for distance in range(1, 6):
        marker.write_bytes(f"-{distance}".encode())
        changed = launch()
        crossings.append(changed["crossingStep"])
        require(changed["steps"] == full["steps"], "Boundary changed movement")
    require(all(a < b for a, b in zip(crossings, crossings[1:])), "Handoff marker ignored")
    launch("--resume", "Trip", error="mismatch")
    scene.write_bytes((root / "Goal9" / SCENE).read_bytes())
    near = launch()
    require(near["crossingStep"] < near["steps"] < full["steps"] and near["goalZMeters"] == -9
            and abs(near["vehicleZMeters"] + 9) < 3, "Nearest goal failed")
    marker.write_bytes(b"-4")
    launch("--resume", "Trip", error="mismatch")
    scene.write_bytes(original)
    require(launch("--resume", "Trip") == full, "Recovery failed")
    # A refused staging file must preserve both committed slots.
    staging = trip / "checkpoint.pending"
    staging.mkdir()
    launch("--finish", "Trip", error="checkpoint")
    require(all(p.read_bytes() == data for p, data in files.items()), "Failed finish changed a slot")
    staging.rmdir()
    require(launch("--finish", "Trip") == full, "Delivery was not committed")
    completed = {p: p.read_bytes() for p in trip.iterdir()}
    require(completed != files and launch("--inspect-save", "Trip") == full
            and launch("--finish", "Trip") == full and launch("--resume", "Trip") == full,
            "Delivery did not survive restart")
    completed_live = launch("--play-resume-check", "Trip")
    check_resume_types(completed_live)
    require(completed_live == dict(live, initialTick=full["steps"]),
            "Completed native resume changed the delivered state")
    require(completed == {p: p.read_bytes() for p in trip.iterdir()}, "Completion was published twice")
    final_slot = trip / "checkpoint-1"
    body = completed[final_slot][:-32]
    field = b"".join(n.to_bytes(8, "big") for n in (3, 1, saved["steps"]))
    require(body.count(field) == 1, "Expected one crossing tick in the completed depot")
    body = body.replace(field, field[:-8] + (47).to_bytes(8, "big"))
    final_slot.write_bytes(body + hashlib.sha256(body).digest())
    launch("--inspect-save", "Trip", error="mismatch")
    final_slot.write_bytes(b"?")
    require(launch("--inspect-save", "Trip") == saved and launch("--finish", "Trip") == full
            and launch("--inspect-save", "Trip") == full, "Completion recovery failed")
    for distance in range(9, 23):
        scene.write_bytes((root / f"Goal{distance}" / SCENE).read_bytes())
        for border in range(1, 6):
            marker.write_bytes(f"-{border}".encode())
            name = f"Route{distance}_{border}"
            control = launch()
            crossing = launch("--save", name)
            if distance == 9 and border == 5:
                launch("--live-foot-check", name, "ShortFoot", error="route")
                require(not (root / "ShortFoot").exists(), "Unsupported foot route created a slot")
                launch("--play-save-foot", name, "ShortFootNative", error="route")
                require(not (root / "ShortFootNative").exists(), "Unsupported native foot route created a slot")
                short = launch("--live-save-check", name, "ShortLive")
                require(short["tick"] > crossing["steps"] and len(list((root / "ShortLive").iterdir())) == 1
                        and launch("--live-inspect", name, "ShortLive") == short,
                        "Shortest route did not preserve its one eligible checkpoint")
            require(crossing["steps"] == crossings[border - 1] and control["goalZMeters"] == -distance
                    and control["deliveries"] == 1 and abs(control["vehicleZMeters"] + distance) < 3
                    and launch("--finish", name) == control and launch("--inspect-save", name) == control,
                    f"Persistence diverged on {name}")
    marker.write_bytes(b"-4")
    scene.write_bytes(original)
    print(json.dumps({"pins": pins, "buildSeconds": seconds, "handoffSteps": crossings,
                      "scope": report["scope"], "routeCombinations": 70, "status": "passed", "result": full}))


def check_vehicle(root, generate, regional_brief):
    path = root / "vehicle.mesh"
    spec = json.loads(regional_brief)
    def brief(data):
        return json.dumps(dict(spec, vehicleSHA256=hashlib.sha256(data).hexdigest()))

    # Exceed the normal 16 KiB template bound on this resource alone.
    data = (CREATE.parents[1] / "Examples/SceneDocumentConsumer/mesh-9.json").read_bytes() + b" " * 16384
    for bad in (False, None, "a" * 63, "A" * 64, "../vehicle.mesh"):
        generate("Custom", json.dumps(dict(spec, vehicleSHA256=bad)), "recipe.vehicleSHA256")
    generate("Custom", json.dumps(dict(schemaVersion=1, goalZMeters=-20, vehicleSHA256="a"*64)), "recipe.")
    rejected = "vehicle.expected_single_regular_file"
    generate("Custom", brief(data), rejected)
    source = root / "Unrelated"
    source.write_bytes(data)
    path.symlink_to(source)
    generate("Custom", brief(data), rejected)
    path.unlink()
    os.link(source, path)
    generate("Custom", brief(data), rejected)
    path.unlink()
    os.mkfifo(path)
    generate("Custom", brief(data), rejected)
    path.unlink()
    require(source.read_bytes() == data, "External input changed")
    path.write_bytes(b"x" * (768 * 1024 + 1))
    generate("Custom", brief(data), rejected)
    path.write_bytes(b"{}")
    generate("Custom", brief(data), "vehicle.sha256_mismatch")
    generate("Custom", brief(b"{}"), "vehicle.invalid_pack")
    require(not (root / "Custom").exists(), "Invalid vehicle published a project")
    path.write_bytes(data)
    created = generate("Custom", brief(data))
    require(created == generate("CustomAgain", brief(data)), "Vehicle generation drifted")
    require(created["filesSHA256"]["Sources/CleanRoomGame/vehicle.mesh"] == hashlib.sha256(data).hexdigest(),
            "Wrong vehicle inventory")
    copy = root / "Custom/Sources/CleanRoomGame/vehicle.mesh"
    copy.write_bytes(data[:-1])
    generate("Custom", brief(data), "verification.changed_file", verify=True)
    copy.write_bytes(data)
    require(generate("Custom", brief(data), verify=True) == dict(created, status="verified"),
            "Vehicle verification did not recover")


def run(root, cli):
    check_template_lock(root)
    check_template_lock(root, regional=True)

    def generate(name, spec, failure=None, tool=cli, verify=False, engine_revision=None):
        command = [sys.executable, CREATE, name, "--scene-cli", tool, "--recipe", spec]
        if engine_revision is not None:
            command += ["--engine-revision", engine_revision]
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
    current_revision = "a" * 40
    current_a = generate("CurrentA", brief, engine_revision=current_revision)
    current_b = generate("CurrentB", brief, engine_revision=current_revision)
    require(current_a == current_b and current_a["pins"]["aegis-engine"] == current_revision,
            "Explicit engine revision changed the generated pin")
    require(generate("CurrentA", brief, verify=True, engine_revision=current_revision)
            == dict(current_a, status="verified"), "Explicit engine revision failed clean verification")
    current_a_files = {path.relative_to(root / "CurrentA"): path.read_bytes()
                       for path in (root / "CurrentA").rglob("*") if path.is_file()}
    current_b_files = {path.relative_to(root / "CurrentB"): path.read_bytes()
                       for path in (root / "CurrentB").rglob("*") if path.is_file()}
    require(current_a_files == current_b_files,
            "Identical explicit engine revision did not create byte-identical projects")
    for revision in ("a" * 39, "A" * 40, "main", "../" + "a" * 40):
        generate("InvalidRevision", brief, "engine_revision.expected_full_lowercase_sha",
                 engine_revision=revision)
    require(not (root / "InvalidRevision").exists(), "Invalid engine revision created a project")
    regional_brief = (BRIEF.parent / "Regional/drive.json").read_text()
    check_vehicle(root, generate, regional_brief)
    regional_current = generate("RegionalCurrent", regional_brief, engine_revision=current_revision)
    require(regional_current["pins"]["aegis-engine"] == current_revision
            and generate("RegionalCurrent", regional_brief, verify=True,
                         engine_revision=current_revision) == dict(regional_current, status="verified"),
            "Explicit engine revision failed regional generation or verification")
    rejected = subprocess.run(
        [sys.executable, CREATE, "RegionalCurrent", "--scene-cli", cli, "--recipe", regional_brief,
         "--engine-revision", current_revision, "--package", "UnknownBuild"],
        cwd=root, capture_output=True, timeout=10)
    require(rejected.returncode == 1 and json.loads(rejected.stdout) ==
            {"status": "failed", "code": "package.unreviewed_regional_revision"}
            and not (root / "UnknownBuild").exists() and not (root / "RegionalCurrent/.build").exists(),
            "Unknown regional pin reached packaging")
    generate("RegionalCurrent", regional_brief, "verification.changed_file", verify=True,
             engine_revision="b" * 40)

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

    require((project / "Package.resolved").read_bytes() == files[Path("Package.resolved")],
            "Pre-build lock changed")
    build = build_package(project, cli, pins)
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


    regional_route(root, cli, generate)


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("Usage: python3 Scripts/test-clean-room-recipe.py <aegis-scene>")
    with tempfile.TemporaryDirectory(prefix="aegis-drive-", dir="/private/tmp") as temp:
        root = Path(temp) / "author"
        root.mkdir()
        run(root, Path(sys.argv[1]).resolve())
