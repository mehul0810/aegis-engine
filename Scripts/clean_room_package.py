"""Local, headless packaging for the two trusted driving templates."""
import hashlib
import json
import math
import os
from pathlib import Path
import platform
import plistlib
import re
import resource
import sys
import tempfile
import time

from clean_room_reports import crossing_tick, unique_fields, validate_driving_route

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Samples/PinnedScene/Scripts"))
from package_inputs import (ASSETS, METAL, check_deployment_floor, resource_manifest, stage_application,
                            verify_resources)
from phase_runner import PhaseError, run_phase

PRODUCT = "CleanRoomGame"
# Bind each regional shader inventory to its reviewed engine checkout.
SHADER_MANIFESTS = {
    "d554379039a222f4429949230b4bb9e9de28da8e": "e4a2df780dff76ecba8ba28b7fadf198142f694cc8023f726df3c8861b093132",
    "e7cfbecc15c0f1d88ca3f868956a3fe30dfd57e8": "b00a8cf81c6cd135f38af79a8e9f345c3cb3c632df4cd0bdd2b2ca24735d4d32",
}
ASSET_FILES = {
    f"{ASSETS}/Scenes/street-v1.json": "612343ebe0e8512b2ed242de384c61799e1f9b5c928b25fc2f2c943ae3ea8a46",
    f"{ASSETS}/Scenes/rig-lab-v1.json": "ea36d91129f0eedc276645bdb45b14b356c374f5c5caff94d1d73de0b68197fd",
}


def require(condition, code):
    if not condition:
        raise ValueError("package." + code)


def validate_report(raw, spec, status):
    require(len(raw) <= 4096, "oversized_report")
    try:
        report = json.loads(raw, object_pairs_hook=unique_fields)
        if spec["schemaVersion"] == 1:
            validate_driving_route(report, spec["goalZMeters"])
            require(len(report) == 9, "unexpected_report")
            return report
    except (ValueError, RecursionError):
        raise ValueError("package.invalid_report") from None
    border = spec["handoffZMeters"]
    crossing = crossing_tick(2 - border)
    goal = spec["goalZMeters"]
    ticks = {"ready": 0, "saved": crossing, "completed": crossing_tick(-goal - 1)}[status]
    expected = dict(schemaVersion=2, status=status, handoffZMeters=border, fallback=False,
                    steps=46 + ticks if ticks else 0, crossingStep=46 + crossing if ticks else 0,
                    owner=2 if ticks else 1, deliveries=int(status == "completed"))
    require(type(report) is dict and set(report) == set(expected) | {"goalZMeters", "vehicleZMeters"}
            and all(type(report[key]) is type(value) and report[key] == value for key, value in expected.items())
            and report["goalZMeters"] == goal and type(report["vehicleZMeters"]) in (int, float)
            and -26 <= report["vehicleZMeters"] <= 2 and abs(report["vehicleZMeters"] - (2 - ticks * (ticks + 1) / 1200)) < 0.002, "invalid_report")
    return report


def smoke(executable, spec, cwd):
    def launch(status, *args):
        raw = run_phase("packaged gameplay", [executable, *args], cwd=cwd, env={"PATH": os.defpath},
                        timeout=5, capture_stdout=True, max_stdout_bytes=4096)
        return validate_report(raw, spec, status)

    full = launch("completed")
    if spec["schemaVersion"] == 2:
        launch("ready", "--inspect")
        saved = launch("saved", "--save", "Trip")
        require(launch("saved", "--inspect-save", "Trip") == saved, "wrong_crossing")
        for action in ("--resume", "--finish", "--inspect-save", "--finish"):
            require(launch("completed", action, "Trip") == full, "divergent_delivery")
    return full


STAGES = ("approach", "driving", "handoff", "delivered")


def inspect_vehicle(executable, cwd, digest):
    raw = run_phase("vehicle registration", [executable, "--inspect-vehicle"], cwd=cwd,
                    env={"PATH": os.defpath}, timeout=5, capture_stdout=True, max_stdout_bytes=4096)
    limits = {"sourceBytes": 768 * 1024, "logicalBytes": 2 * 1024 * 1024,
              "tableBytes": 8 * 1024 * 1024, "tableBudgetBytes": 8 * 1024 * 1024,
              "vertices": 4096, "triangles": 4096, "materials": 16, "submeshes": 64}
    try:
        report = json.loads(raw, object_pairs_hook=unique_fields)
        require(type(report) is dict and report.keys() == limits.keys() | {"sha256"}
                and report["sha256"] == digest and report["tableBytes"] <= report["tableBudgetBytes"]
                and all(type(report[key]) is int and 0 < report[key] <= limit for key, limit in limits.items()),
                "invalid_vehicle_report")
    except (ValueError, TypeError, RecursionError):
        raise ValueError("package.invalid_vehicle_report") from None
    return report


def validate_render_report(raw, control):
    """Check the packaged consumer's fixed route, reset and stride contract."""
    require(len(raw) <= 4096, "oversized_render_report")
    try:
        data = json.loads(raw, object_pairs_hook=unique_fields)
        require(type(data) is dict and set(data) == {"scope", "width", "height", "pixelsSHA256",
                                                     "strideCheck", "resetMatched", "route"}
                and data["scope"] == "offscreen" and data["resetMatched"] is True
                and type(data["width"]) is int and type(data["height"]) is int
                and (data["width"], data["height"]) == (640, 360)
                and data["route"] == control
                and all(type(data["route"][key]) is type(value) for key, value in control.items()),
                "render_route_mismatch")
        hashes = data["pixelsSHA256"]
        require(type(hashes) is dict and set(hashes) == set(STAGES)
                and all(re.fullmatch("[0-9a-f]{64}", value) for value in hashes.values())
                and len(set(hashes.values())) == len(STAGES), "invalid_stage_hashes")
        gait = data["strideCheck"]
        require(set(gait) == {"plantedDriftMeters", "swingClearanceMeters", "oppositePosePixels", "arms"}
                and type(gait["plantedDriftMeters"]) in (int, float)
                and type(gait["swingClearanceMeters"]) in (int, float)
                and type(gait["oppositePosePixels"]) is int
                and 0 <= gait["plantedDriftMeters"] <= 0.002 and 0.06 <= gait["swingClearanceMeters"] < 0.2
                and 100 <= gait["oppositePosePixels"] <= 640 * 360, "invalid_stride")
        arms = gait["arms"]
        measurements = {"minimumWristTravelMeters", "minimumElbowRangeRadians", "maximumWristStepMeters",
                        "sleeveMarginMeters", "minimumDigitTravelMeters"}
        require(set(arms) == measurements | {"jointCount", "vertexCount", "minimumArmPixels", "cycleSHA256"}
                and all(type(arms[key]) in (int, float) and math.isfinite(arms[key]) for key in measurements)
                and arms["minimumWristTravelMeters"] >= 0.35 and arms["minimumElbowRangeRadians"] >= 0.25
                and 0 < arms["maximumWristStepMeters"] <= 0.15 and arms["sleeveMarginMeters"] >= 0.001
                and arms["minimumDigitTravelMeters"] >= 0.002
                and type(arms["jointCount"]) is int and arms["jointCount"] == 25
                and type(arms["vertexCount"]) is int and arms["vertexCount"] == 2080
                and type(arms["minimumArmPixels"]) is int and 40 <= arms["minimumArmPixels"] <= 640 * 360
                and re.fullmatch("[0-9a-f]{64}", arms["cycleSHA256"]), "invalid_arm_motion")
    except (KeyError, TypeError, OverflowError, RecursionError, json.JSONDecodeError):
        raise ValueError("package.invalid_render_report") from None
    return data


def verify_preview_pixels(directory, hashes):
    reader = Path(__file__).resolve().with_name("compare-route-png.swift")
    decoded = run_phase("decode previews", ["swift", reader, "--inspect-bgra", "640", "360",
                        directory.resolve(), *(s + ".png" for s in STAGES)], timeout=60, capture_stdout=True)
    expected = [{"name": s + ".png", "bgra": hashes[s]} for s in STAGES]
    require(json.loads(decoded, object_pairs_hook=unique_fields) ==
            dict(mode="inspect-bgra", width=640, height=360, frames=expected), "preview_pixels_mismatch")


def capture_previews(executable, cwd, directory, control):
    """Run only the relocated, verified app. No foreground window or screen capture."""
    def render():
        raw = run_phase("offscreen route", [executable, "--play-render-check"], cwd=cwd,
                        env={"PATH": os.defpath}, timeout=30, capture_stdout=True, max_stdout_bytes=4096)
        return validate_render_report(raw, control)

    first = render()
    directory.mkdir()
    digests = {}
    for stage in STAGES:
        image = directory / (stage + ".png")
        with image.open("xb") as stream:
            run_phase("offscreen " + stage, [executable, "--capture-stage", stage], cwd=cwd,
                      env={"PATH": os.defpath}, timeout=30, stdout_target=stream, max_stdout_bytes=2_000_000)
        with image.open("rb") as stream:
            encoded = stream.read(2_000_001)
        require(0 < len(encoded) <= 2_000_000, "invalid_preview_size")
        digests[image.name] = hashlib.sha256(encoded).hexdigest()
    verify_preview_pixels(directory, first["pixelsSHA256"])
    require(render() == first, "render_restart_mismatch")
    return {"render": first, "pngSHA256": digests, "restartMatched": True}


def package(project, output, spec, receipt, *, with_previews=False):
    """Consume only a newly generated private tree, never the submitted directory."""
    start = time.monotonic()
    regional = spec["schemaVersion"] == 2
    if regional:
        revision = receipt["pins"]["aegis-engine"]
        require(revision in SHADER_MANIFESTS, "unreviewed_regional_revision")
    bundle = ("RegionalDrive" if regional else "AuthoredDrive") + "_CleanRoomGame.bundle"
    bundles = (bundle, ASSETS, METAL) if regional else (bundle, ASSETS)
    names = ["scene.json", "mesh-9.json"] + (["handoff.txt"] if regional else [])
    if "vehicleSHA256" in spec:
        names.append("vehicle.mesh")
    expected = dict(ASSET_FILES)
    for name in names:
        expected[f"{bundle}/{name}"] = receipt["filesSHA256"][f"Sources/{PRODUCT}/{name}"]
    output.mkdir()
    app = output / (PRODUCT + ".app")
    try:
        with tempfile.TemporaryDirectory(dir=output.parent) as work:
            root = Path(work).resolve() / "game"
            project.rename(root)
            build = ("swift", "build", "-c", "release", "-j", "2", "--force-resolved-versions",
                     "-debug-info-format", "none")
            run_phase("release build", build, cwd=root, timeout=300, stdout_target=sys.stderr)
            build_seconds = time.monotonic() - start
            products = Path(run_phase("product lookup", (*build, "--show-bin-path"), cwd=root,
                                      timeout=30, capture_stdout=True).strip()).resolve(strict=True)
            require((root / ".build") in products.parents, "unexpected_build_directory")
            require(resource_manifest(root, names=("Package.swift", "Package.resolved")) ==
                    {key: receipt["filesSHA256"][key] for key in ("Package.swift", "Package.resolved")},
                    "inputs_changed")
            for identity, pin in receipt["pins"].items():
                checkout = root / ".build/checkouts" / ("JoltPhysics" if identity == "joltphysics" else identity)
                actual = run_phase("pin check", ("git", "rev-parse", "HEAD"), cwd=checkout,
                                   timeout=5, capture_stdout=True).strip()
                require(actual == pin, "unexpected_revision")
            if regional:
                shaders = resource_manifest(root / ".build/checkouts/aegis-engine", components=("Shaders",),
                                            names=("Geometry", "PostProcessing"))
                digest = hashlib.sha256(json.dumps(shaders, sort_keys=True).encode()).hexdigest()
                require(digest == SHADER_MANIFESTS[revision], "unreviewed_shaders")
                expected.update({f"{METAL}/{path}": value for path, value in shaders.items()})
            staged = root / app.name
            stage_application(products, staged, expected, bundles=bundles, executable=PRODUCT,
                              identifier="org.aegisengine.cleanroomgame", display_name="Clean Room Game",
                              run_phase=run_phase, sign_timeout=30)
            staged.rename(app)
        # No original SwiftPM build tree remains for Bundle.module to fall back to.
        executable = app / "Contents/MacOS" / PRODUCT
        run_phase("relocated signature", ("/usr/bin/codesign", "--verify", "--strict", app), timeout=30)
        resources = resource_manifest(app, components=("Contents", "Resources"))
        verify_resources(resources, expected, bundles=bundles)
        with (app / "Contents/Info.plist").open("rb") as stream:
            minimum = plistlib.load(stream)["LSMinimumSystemVersion"]
        info = run_phase("deployment check", ("xcrun", "vtool", "-show-build", executable),
                         timeout=10, capture_stdout=True)
        check_deployment_floor(minimum, info)
        arch = run_phase("architecture", ("lipo", "-archs", executable), timeout=10, capture_stdout=True)
        swift = run_phase("toolchain", ("swift", "--version"), timeout=10, capture_stdout=True)
        with tempfile.TemporaryDirectory(dir=output.parent) as runtime:
            result = smoke(executable.resolve(), spec, runtime)
            extra = {}
            if "vehicleSHA256" in spec:
                extra["vehicle"] = inspect_vehicle(executable.resolve(), runtime, spec["vehicleSHA256"])
            if with_previews:
                extra["previews"] = capture_previews(executable.resolve(), runtime, output / "previews", result)
        return {"schemaVersion": 1, "scope": "local_headless_app",
                "buildSeconds": build_seconds, "packageAndCheckSeconds": time.monotonic() - start,
                "maxChildRSSBytes": resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss,
                "signatureVerified": True, "headlessChecksPassed": True, "signing": "ad-hoc", "minimumOS": minimum,
                "hostOS": platform.mac_ver()[0], "architectures": arch.split(), "swift": swift.strip(),
                "recipe": spec, "inputs": receipt, "appSHA256ByPath": resource_manifest(app),
                "result": result, **extra}
    except PhaseError as error:
        print(error, file=sys.stderr)
        raise ValueError("package.phase_failed") from None
