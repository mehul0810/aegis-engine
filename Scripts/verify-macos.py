#!/usr/bin/env python3
"""Run native AEGIS checks on a developer Mac, outside GitHub Actions."""

import argparse
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
sys.dont_write_bytecode = True
sys.path.insert(0, str(ROOT / "Samples/PinnedScene/Scripts"))
from phase_runner import PhaseError, PhaseFailure, PhaseOutputLimit, PhaseTimeout, run_phase

PHASE_SECONDS = 25 * 60
JOBS = ("--jobs", "2")
LOCK = ("--force-resolved-versions",)
PYTHON = (sys.executable, "-B")


def check_metalfx(raw):
    report = json.loads(raw)
    expected = {"640x360": "accepted", "384x216": "accepted", "400x200": "rejected"}
    if (not isinstance(report, dict) or type(report.get("schemaVersion")) is not int
            or report["schemaVersion"] != 1 or report.get("dimensionControls") != expected):
        raise ValueError("Invalid MetalFX capability controls")
    device = report.get("deviceName")
    reason = report.get("reason")
    if report.get("status") == "supported" and isinstance(device, str) and device.strip() and reason is None:
        return True
    if report.get("status") == "unsupported" and reason in (
        "metalfx_temporal_scaler_not_supported", "metal_device_unavailable", "reactive_mask_api_requires_macos_14_4"
    ):
        print(f"SKIP MetalFX renderer pilot: {reason}", flush=True)
        return False
    raise ValueError("Unexpected MetalFX capability result")


def tests(run, revision):
    run(*PYTHON, "Scripts/test-pinned-scene-packaging.py")
    with tempfile.TemporaryDirectory(prefix="aegis-production-shaders-") as directory:
        run(*PYTHON, "Scripts/compile-production-metallib.py", "--out", directory)
        run("swift", "test", *JOBS, *LOCK, env=dict(os.environ, AEGIS_TEST_PRODUCTION_METALLIB=directory))
    with tempfile.TemporaryDirectory(prefix="aegis-registration-") as directory:
        probe = Path(directory) / "check-jolt-registration"
        run("xcrun", "--sdk", "macosx", "clang++", "-std=c++17", "-DNDEBUG", "-I", ".build/checkouts/JoltPhysics",
            "Scripts/test-jolt-registration.cpp", "-o", probe)
        for scenario in ("mismatch", "foreign", "foreign-hooks", "allocator", "types", "success"):
            run(probe, scenario)
    run(*PYTHON, "Scripts/run-parser-corpus.py")
    run("swift", "build", "-c", "release", *JOBS, *LOCK, "--package-path", "Samples/PinnedScene")
    run(*PYTHON, "Samples/PinnedScene/Scripts/check.py", "Samples/PinnedScene/.build/release/PinnedScene",
        "--candidate", ".")
    run(*PYTHON, "Scripts/test-compare-route-png.py")


def release(run, revision):
    build = ("swift", "build", "-c", "release", *JOBS, *LOCK)
    run(*build)
    products = Path(run(*build, "--show-bin-path", capture_stdout=True).strip()).resolve(strict=True)
    if (ROOT / ".build").resolve() not in products.parents:
        raise ValueError("Unexpected SwiftPM release product location")
    benchmark = products / "aegis-benchmark"
    run("bash", "Scripts/test-jolt-admission.sh", products)
    if os.uname().machine == "arm64":
        run(*PYTHON, "Scripts/test-symbolicate-native-fault.py", products / "aegis-demo")
    else:
        print("SKIP arm64 symbol lookup on a different architecture", flush=True)
    run(*PYTHON, "Scripts/test-demo-arguments.py", products / "aegis-demo", "--with-metal")
    run(*PYTHON, "Scripts/test-sector-checkpoint.py")
    run(*PYTHON, "Scripts/test-scene-authoring-cli.py", products / "aegis-scene", "--with-metal")
    run(*PYTHON, "Scripts/compile-metal-shaders.py")
    run(*PYTHON, "Scripts/test-shadow-image-reference.py", benchmark, revision)
    run(*PYTHON, "Scripts/test-ibl-hdr-importance.py", benchmark)
    run(*PYTHON, "Scripts/test-ibl-hdr-heldout.py", benchmark)
    run(*PYTHON, "Scripts/test-ibl-hdr-heldout.py", "--owen", benchmark)
    run(benchmark, "--ibl-probe-check")
    run(benchmark, "--street-grain-check")
    capability = run(benchmark, "--metalfx-capability-check", capture_stdout=True)
    print(capability, flush=True)
    if check_metalfx(capability):
        run(benchmark, "--metalfx-pilot")
    run(*PYTHON, "Scripts/test-scene-snapshot-lod-technique-evidence.py", benchmark, revision)
    run(benchmark, "--scene-snapshot-culling-report")
    run(benchmark, "--visibility-check", "--hi-z")
    run(*PYTHON, "Scripts/test-clean-room-consumer.py")
    run("swift", "run", "-c", "release", *JOBS, *LOCK, "--package-path", "Examples/CleanRoomGame", "CleanRoomGame")
    run(*PYTHON, "Scripts/run-clean-room-candidate.py", "--require-metal", "--engine-revision", revision)
    for script in ("static-mesh-preflight", "static-gltf-compiler", "asset-manifest", "asset-material-dedup",
                   "blender-static-manifest"):
        run(*PYTHON, f"Scripts/test-{script}.py", benchmark)
    run("bash", "Scripts/run-asset-regressions.sh", products)
    run(benchmark, "--ibl-image-sampling-report", stdout_target=subprocess.DEVNULL)


def sanitizer(run, revision):
    # Keep instrumented objects separate from the products used for normal readbacks.
    run("swift", "test", *JOBS, *LOCK, "--scratch-path", ".build/verification-asan",
        "--sanitize=address", "--filter", "AegisCoreTests|AegisPhysicsTests")


PHASES = {"tests": tests, "release": release, "sanitizer": sanitizer}


def clean_revision(expected=None):
    def git(*args):
        return subprocess.check_output(["git", *args], cwd=ROOT, text=True, timeout=10).strip()

    revision = git("rev-parse", "--verify", "HEAD^{commit}")
    if expected is not None and expected != revision:
        raise ValueError("Checkout revision changed during local verification")
    if git("status", "--porcelain", "--untracked-files=normal"):
        raise ValueError("Native verification needs a clean checkout to match the archived candidate revision")
    return revision


class PhaseDeadline(PhaseError):
    """The next command could not start within the phase budget."""


def failure_receipt(name, revision, step, error):
    """Classify the direct child only. A shell exit such as 134 does not prove a signal."""
    receipt = dict(schemaVersion=1, engineRevision=revision, phase=name, step=step)
    if isinstance(error, PhaseFailure):
        if error.returncode < 0:
            receipt.update(outcome="signal", signal=-error.returncode)
        else:
            receipt.update(outcome="exit", exitStatus=error.returncode)
    elif isinstance(error, PhaseDeadline):
        receipt.update(outcome="phaseDeadline")
    elif isinstance(error, PhaseTimeout):
        receipt.update(outcome="timeout")
    elif isinstance(error, PhaseOutputLimit):
        receipt.update(outcome="outputLimit")
    else:
        receipt.update(outcome="phaseFailure")
    return receipt


def verify(name, revision):
    clean_revision(revision)
    deadline = time.monotonic() + PHASE_SECONDS

    step = 0

    def run(*command, **options):
        nonlocal step
        step += 1
        try:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise PhaseDeadline(f"{name} exceeded the {PHASE_SECONDS}s phase budget")
            return run_phase(name, command, cwd=ROOT, timeout=remaining, **options)
        except PhaseError as error:
            record = failure_receipt(name, revision, step, error)
            print("Native phase failure: " + json.dumps(record, sort_keys=True), file=sys.stderr, flush=True)
            raise

    run("swift", "--version")
    run(*PYTHON, "Scripts/check-security-policy.py")
    PHASES[name](run, revision)
    clean_revision(revision)
    print(f"PASS local macOS {name} (checkout HEAD {revision})", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--phase", choices=list(PHASES), help="Run one phase for diagnosis. Default runs all three.")
    args = parser.parse_args()
    if sys.platform != "darwin" or os.environ.get("GITHUB_ACTIONS") == "true":
        parser.error("Run directly on a local Mac with Xcode and Metal access")
    for key in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GITHUB_SHA", "PYTHONOPTIMIZE",
                "AEGIS_TEST_PRODUCTION_METALLIB", "AEGIS_CLUSTER_LOD_CAPTURE_DIR"):
        os.environ.pop(key, None)
    os.environ["PYTHONDONTWRITEBYTECODE"] = "1"
    # An absent label is valid for a single diagnostic run. Never invent a hardware class.
    os.environ.pop("AEGIS_BENCHMARK_RUNNER_CLASS", None)
    revision = clean_revision()
    print(f"Local macOS verification at {revision}", flush=True)
    for name in ([args.phase] if args.phase else PHASES):
        verify(name, revision)


def terminate(signum, frame):
    raise SystemExit(128 + signum)


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, terminate)
    try:
        main()
    except (OSError, PhaseError, ValueError, subprocess.SubprocessError) as error:
        sys.exit(f"Local macOS verification failed: {error}")
