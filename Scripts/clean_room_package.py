"""Local, headless packaging for the two trusted driving templates."""
import hashlib
import json
import os
from pathlib import Path
import platform
import plistlib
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
# SHA-256 of the sorted path-to-digest map from the regional engine pin.
SHADER_MANIFEST = "1451fae01c8e9b9f1c4603691d0fe2e4e11b23da2b5c63a6e25677988b68fd06"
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
                        timeout=5, capture_stdout=True)
        return validate_report(raw, spec, status)

    full = launch("completed")
    if spec["schemaVersion"] == 2:
        launch("ready", "--inspect")
        saved = launch("saved", "--save", "Trip")
        require(launch("saved", "--inspect-save", "Trip") == saved, "wrong_crossing")
        for action in ("--resume", "--finish", "--inspect-save", "--finish"):
            require(launch("completed", action, "Trip") == full, "divergent_delivery")
    return full


def package(project, output, spec, receipt):
    """Consume only a newly generated private tree, never the submitted directory."""
    start = time.monotonic()
    regional = spec["schemaVersion"] == 2
    bundle = ("RegionalDrive" if regional else "AuthoredDrive") + "_CleanRoomGame.bundle"
    bundles = (bundle, ASSETS, METAL) if regional else (bundle, ASSETS)
    names = ["scene.json", "mesh-9.json"] + (["handoff.txt"] if regional else [])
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
                require(digest == SHADER_MANIFEST, "unreviewed_shaders")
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
        return {"schemaVersion": 1, "scope": "local_headless_app",
                "buildSeconds": build_seconds, "packageAndCheckSeconds": time.monotonic() - start,
                "maxChildRSSBytes": resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss,
                "signatureVerified": True, "headlessChecksPassed": True, "signing": "ad-hoc", "minimumOS": minimum,
                "hostOS": platform.mac_ver()[0], "architectures": arch.split(), "swift": swift.strip(),
                "recipe": spec, "inputs": receipt, "appSHA256ByPath": resource_manifest(app),
                "result": result}
    except PhaseError as error:
        print(error, file=sys.stderr)
        raise ValueError("package.phase_failed") from None
