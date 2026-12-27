#!/usr/bin/env python3
"""Build and run the clean-room route against the current AEGIS checkout."""

import base64
import copy
import hashlib
import json
import argparse
import os
import re
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from typing import Optional

from clean_room_reports import unique_fields, validate_driving_route


ROOT = Path(__file__).absolute().parents[1]
sys.path.insert(0, str(ROOT / "Samples/PinnedScene/Scripts"))
from phase_runner import PhaseError, run_phase

SOURCE = ROOT / "Examples" / "CleanRoomGame" / "Sources" / "CleanRoomGame" / "main.swift"
SCENE_PROBE_SOURCE = ROOT / "Examples" / "SceneDocumentConsumer" / "main.swift"
REGISTRATION_SOURCE = SCENE_PROBE_SOURCE.with_name("TechniqueRegistration.swift")
SCENE_PROBE_FIXTURE = ROOT / "Examples" / "SceneDocumentConsumer" / "scene-v1.json"
SCENE_MESH_FIXTURE = ROOT / "Examples" / "SceneDocumentConsumer" / "mesh-9.json"
COOK_SOURCE = ROOT / "Tests" / "Fixtures" / "AssetMaterialDedupV1" / "room-corner.gltf"
COOK_FIXTURE = "scene-document-room-corner-cook-v1"
CONSUMER_LOD_ID = "scene.snapshot.lod.screen-space"
CONSUMER_FULL_ID = "scene.snapshot.full-detail"
CONSUMER_LOD_WORKLOAD = "scene.document.consumer.lod.synthetic.v1"
CONSUMER_LOD_FIXTURE = "scene-document-consumer-lod-v1"
WINDOW_FIXTURE = "scene-document-rebased-window-v1"
WINDOW_RENDER_CASES = ((1, False, 3), (1, True, 1), (999_999_998, True, 1))


class TechniqueEvidenceError(ValueError):
    pass


def validate_technique_evidence(report: dict, engine_revision: str, fixture_sha256: str,
                                expected_device: str, *, include_pixels: bool = False) -> None:
    if not isinstance(report, dict) or type(report.get("schemaVersion")) is not int or report["schemaVersion"] != 1:
        raise TechniqueEvidenceError("unsupported consumer technique evidence schema")
    if report.get("engineRevision") != engine_revision or re.fullmatch(r"[0-9a-f]{40}", engine_revision) is None:
        raise TechniqueEvidenceError("consumer technique evidence revision does not match the candidate")
    if report.get("workloadID") != CONSUMER_LOD_WORKLOAD or report.get("fixtureID") != CONSUMER_LOD_FIXTURE:
        raise TechniqueEvidenceError("consumer technique workload or fixture identity is unexpected")
    if report.get("fixtureSHA256") != fixture_sha256 or re.fullmatch(r"[0-9a-f]{64}", fixture_sha256) is None:
        raise TechniqueEvidenceError("consumer technique evidence fixture digest does not match its inputs")
    if report.get("evidenceScope") != "engine_owned_synthetic_candidate_consumer":
        raise TechniqueEvidenceError("consumer evidence scope is missing or too broad")
    if report.get("hardwareScopeID") != expected_device or not expected_device.strip():
        raise TechniqueEvidenceError("consumer technique evidence device identity does not match the Metal renderer")

    selected = report.get("selected")
    if not isinstance(selected, dict):
        raise TechniqueEvidenceError("selected consumer technique evidence is missing")
    if (selected.get("selectedTechniqueID") != CONSUMER_LOD_ID
            or selected.get("appliedTechniqueID") != CONSUMER_LOD_ID
            or selected.get("rendererObservedTechniqueID") != CONSUMER_LOD_ID
            or selected.get("selectionReason") != "preferred_technique_available"):
        raise TechniqueEvidenceError("selected consumer technique differs from renderer-observed execution")
    if (type(selected.get("redVisiblePixelCount")) is not int
            or selected["redVisiblePixelCount"] != 0
            or type(selected.get("greenVisiblePixelCount")) is not int
            or not 100 < selected["greenVisiblePixelCount"] <= 320 * 180
            or not isinstance(selected.get("readbackSHA256"), str)
            or re.fullmatch(r"[0-9a-f]{64}", selected["readbackSHA256"]) is None):
        raise TechniqueEvidenceError("selected consumer readback does not prove the LOD path rendered")

    fallback = report.get("fallback")
    if not isinstance(fallback, dict):
        raise TechniqueEvidenceError("consumer fallback evidence is missing")
    if (fallback.get("selectedTechniqueID") != CONSUMER_FULL_ID
            or fallback.get("appliedTechniqueID") != CONSUMER_FULL_ID
            or fallback.get("rendererObservedTechniqueID") != CONSUMER_FULL_ID
            or fallback.get("selectionReason") != "declared_fallback_selected"):
        raise TechniqueEvidenceError("forced consumer fallback differs from renderer-observed execution")
    if (type(fallback.get("redVisiblePixelCount")) is not int
            or not 100 < fallback["redVisiblePixelCount"] <= 320 * 180
            or type(fallback.get("greenVisiblePixelCount")) is not int
            or fallback["greenVisiblePixelCount"] != 0
            or not isinstance(fallback.get("readbackSHA256"), str)
            or re.fullmatch(r"[0-9a-f]{64}", fallback["readbackSHA256"]) is None):
        raise TechniqueEvidenceError("fallback readback does not prove the full-detail path rendered")
    if report.get("fallbackReason") != "declared_fallback_selected":
        raise TechniqueEvidenceError("catalog did not report its declared fallback decision")
    if report.get("unavailableLODResourceRejected") is not True:
        raise TechniqueEvidenceError("catalog did not reject the unavailable LOD resource")
    if selected["readbackSHA256"] == fallback["readbackSHA256"]:
        raise TechniqueEvidenceError("selected LOD and full-detail fallback readbacks are indistinguishable")
    validate_registration(report, include_pixels)


def validate_registration(report: dict, include_pixels: bool) -> None:
    registration = report.get("registration")
    if not isinstance(registration, dict):
        raise TechniqueEvidenceError("missing renderer registration evidence")

    def integer(row, key, low, high):
        value = row.get(key)
        if type(value) is not int or not low <= value <= high:
            raise TechniqueEvidenceError(f"invalid registration {key}")
        return value

    integer(registration, "schemaVersion", 1, 1)
    limit = 4 << 20
    integer(registration, "residentLimit", limit, limit)
    full = integer(registration, "fullBytes", 1, limit - 1)
    lod = integer(registration, "lodBytes", full + 1, limit)
    competing = limit - lod + 1
    peak = max(lod, competing + full)
    integer(registration, "competingBytes", competing, competing)
    integer(registration, "deniedResidentBytes", limit + 1, limit + 1)
    integer(registration, "peakResidentBytes", peak, peak)
    integer(registration, "targetBytes", 1, limit)
    staging = integer(registration, "peakStagingBytes", 1, limit)
    # Both sets pack the same largest mesh. The upload scratch is released before drawing.
    integer(registration, "peakEstimatedBytes", peak + staging, peak + staging)
    integer(registration, "peakLeases", 3, 3)
    integer(registration, "elapsedNanoseconds", 1, 120_000_000_000)
    integer(registration, "peakRSSBytes", 1, 512 << 20)
    for key in ("finalBytes", "finalEstimatedBytes", "finalLeases"):
        integer(registration, key, 0, 0)

    binding = registration.get("deviceBindingSHA256")
    if not isinstance(binding, str) or not re.fullmatch(r"[0-9a-f]{64}", binding):
        raise TechniqueEvidenceError("invalid registration device binding")
    scope = hashlib.sha256(
        f"registration-v1|{report['engineRevision']}|{report['fixtureSHA256']}|{binding}".encode()
    ).hexdigest()
    if registration.get("refusedContexts") != [
        "revision", "workload", "hardware", "api", "device", "format", "queue", "targets", "readback"
    ]:
        raise TechniqueEvidenceError("missing registration and draw refusal controls")
    frames = registration.get("frames")
    if not isinstance(frames, list) or len(frames) != 3:
        raise TechniqueEvidenceError("registration must include admission, fallback and recovery")
    for frame, denied in zip(frames, (False, True, False)):
        if not isinstance(frame, dict):
            raise TechniqueEvidenceError("invalid registration frame")
        renderer = full if denied else lod
        for key, count in (("registeredMeshes", 1 if denied else 2), ("rendererBytes", renderer),
                           ("residentBytes", renderer + (competing if denied else 0)),
                           ("liveLeases", 2 if denied else 1)):
            integer(frame, key, count, count)
        reference = report["fallback" if denied else "selected"]
        for role, preferred, fallback, resource in (
            ("registration", "mesh.full-and-lod", "mesh.full", "registration"),
            ("draw", CONSUMER_LOD_ID, CONSUMER_FULL_ID, "consumer-lod-levels"),
        ):
            reasons = [{"unavailableResource": {"_0": resource, "_1": "unavailable"}}] if denied else []
            if frame.get(role) != dict(engineRevision=report["engineRevision"], workloadID=report["workloadID"],
                                       hardwareScopeID=scope, requestedID=preferred, rejections=reasons,
                                       selectedID=fallback if denied else preferred, reason=reference["selectionReason"]):
                raise TechniqueEvidenceError(f"unexpected {role} provenance, decision or reason")
        execution = frame.get("execution")
        if execution != reference or execution["readbackSHA256"] != registration.get("fullSHA256" if denied else "lodSHA256"):
            raise TechniqueEvidenceError("registered frame differs from calibration or execution evidence")
        for key in ("greenVisiblePixelCount", "redVisiblePixelCount"):
            integer(execution, key, reference[key], reference[key])
        if include_pixels:
            validate_technique_pixels(frame.get("bgra"), execution)
        elif "bgra" in frame:
            raise TechniqueEvidenceError("unexpected diagnostic pixels")


def validate_technique_pixels(encoded, execution: dict) -> None:
    byte_count = 320 * 180 * 4
    if not isinstance(encoded, str) or len(encoded) != byte_count * 4 // 3:
        raise TechniqueEvidenceError("wrong size for registration BGRA readback")
    try:
        data = base64.b64decode(encoded, validate=True)
    except ValueError as error:
        raise TechniqueEvidenceError("invalid registration BGRA encoding") from error
    if len(data) != byte_count or hashlib.sha256(data).hexdigest() != execution["readbackSHA256"]:
        raise TechniqueEvidenceError("registration BGRA digest mismatch")
    red = green = 0
    for b, g, r in zip(data[0::4], data[1::4], data[2::4]):
        red += r > 32 and r > max(g, b) + 20
        green += g > 32 and g > max(r, b) + 20
    if (red, green) != (execution["redVisiblePixelCount"], execution["greenVisiblePixelCount"]):
        raise TechniqueEvidenceError("registration BGRA color counts differ from execution")


def validate_window_render(report: dict, engine_revision: str, fixture_sha256: str, device: str) -> None:
    if (not isinstance(report, dict) or report.get("schemaVersion") != 1
            or report.get("engineRevision") != engine_revision or report.get("fixtureID") != WINDOW_FIXTURE
            or report.get("fixtureSHA256") != fixture_sha256 or report.get("device") != device
            or (report.get("width"), report.get("height")) != (320, 180)):
        raise ValueError("world-window render identity is missing or does not match the candidate")
    frames = report.get("frames")
    if not isinstance(frames, list) or len(frames) != len(WINDOW_RENDER_CASES):
        raise ValueError("world-window render is missing its checkpoints or readback control")
    for frame, (segment, culling, submitted) in zip(frames, WINDOW_RENDER_CASES):
        if (not isinstance(frame, dict) or frame.get("segmentCenter") != segment
                or frame.get("frustumCulling") is not culling or frame.get("inputInstances") != 3
                or type(frame.get("submittedInstances")) is not int or frame["submittedInstances"] != submitted
                or frame.get("drawCalls") != 1):
            raise ValueError("world-window render did not submit the expected active instances")
        pixels = frame.get("geometryPixelCount")
        digest = frame.get("readbackSHA256")
        if (type(pixels) is not int or not 0 < pixels <= 320 * 180
                or not isinstance(digest, str) or re.fullmatch(r"[0-9a-f]{64}", digest) is None):
            raise ValueError("world-window render did not prove a nonempty Metal image")
        if (pixels, digest) != (frames[0]["geometryPixelCount"], frames[0]["readbackSHA256"]):
            raise ValueError("rebased or culled window readback differs from the full-submission control")


def validate_cooked_frame(frame: dict, max_pixels: int, label: str) -> None:
    if (not isinstance(frame, dict) or frame.get("drawCalls") != 3
            or type(frame.get("geometryPixelCount")) is not int or not 0 < frame["geometryPixelCount"] <= max_pixels
            or not isinstance(frame.get("readbackSHA256"), str)
            or re.fullmatch(r"[0-9a-f]{64}", frame["readbackSHA256"]) is None):
        raise ValueError(f"missing nonempty readback for {label}")


def validate_cooked_asset(report: dict, engine_revision: str, scene_sha256: str, source: bytes,
                          device: Optional[str]) -> None:
    if (not isinstance(report, dict) or report.get("schemaVersion") != 1 or report.get("fixtureID") != COOK_FIXTURE
            or report.get("engineRevision") != engine_revision or report.get("sceneSHA256") != scene_sha256
            or report.get("source") != {"bytes": len(source), "sha256": hashlib.sha256(source).hexdigest()}):
        raise ValueError("cooked asset fixture or revision does not match the candidate")
    if (report.get("vertices") != 12 or report.get("triangles") != 6 or report.get("materialMap") != [0, 0, 1]
            or type(report.get("logicalBytes")) is not int or not 0 < report["logicalBytes"] <= 65_536):
        raise ValueError("cooked asset did not retain the expected geometry and material mapping")

    variants = ("v5", "binary", "materialControl")
    pack_digests = []
    for variant in variants:
        pack = report.get(variant)
        if (not isinstance(pack, dict) or type(pack.get("bytes")) is not int or not 0 < pack["bytes"] <= 65_536
                or not isinstance(pack.get("sha256"), str) or re.fullmatch(r"[0-9a-f]{64}", pack["sha256"]) is None):
            raise ValueError(f"missing cooked artifact identity for {variant}")
        pack_digests.append(pack["sha256"])
    if len(set(pack_digests)) != len(variants):
        raise ValueError("the source import, binary cook and material control must identify distinct artifacts")

    render = report.get("render")
    if device is None and render is None:
        return
    if (not isinstance(render, dict) or not device or render.get("device") != device
            or (render.get("width"), render.get("height")) != (320, 180)):
        raise ValueError("cooked asset readback does not match the candidate Metal device and extent")
    for variant in variants:
        validate_cooked_frame(render.get(variant), 320 * 180, variant)
    if render["v5"] != render["binary"]:
        raise ValueError("cooked binary did not match the V5 readback")
    changed = render.get("controlChangedPixels")
    if (type(changed) is not int or not 100 < changed <= 320 * 180
            or render["v5"]["readbackSHA256"] == render["materialControl"]["readbackSHA256"]):
        raise ValueError("valid material control did not produce a distinct readback")
    resize = render.get("resize")
    if not isinstance(resize, dict) or (resize.get("width"), resize.get("height")) != (256, 144):
        raise ValueError("cooked renderer did not report the expected resize")
    for variant in ("v5", "binary"):
        run = resize.get(variant)
        if not isinstance(run, dict) or run.get("residentMeshLogicalBytes") != report["logicalBytes"]:
            raise ValueError(f"{variant} resize run did not account for the admitted mesh")
        original = run.get("originalTargetHeapBytes")
        resized = run.get("resizedTargetHeapBytes")
        if (type(original) is not int or type(resized) is not int or min(original, resized) <= 0
                or run.get("overlapReservedTargetHeapBytes") != original + resized or original + resized > 4 * 1_024**2):
            raise ValueError(f"{variant} resize run did not account for the target generation overlap")
        if any(type(run.get(key)) is not int or run[key] != 0 for key in
               ("finalMeshLogicalBytes", "finalMeshLeaseCount", "finalReservedTargetHeapBytes")):
            raise ValueError(f"{variant} resize run retained resources after teardown")
        validate_cooked_frame(run.get("frame"), 256 * 144, f"resized {variant}")
    if resize["v5"]["frame"] != resize["binary"]["frame"]:
        raise ValueError("cooked binary did not match the resized V5 readback")
    offscreen = resize.get("offscreen")
    if (not isinstance(offscreen, dict) or offscreen.get("evidenceScope") != "synthetic"
            or offscreen.get("physicalQualificationEligible") is not False):
        raise ValueError("offscreen frame measurements must stay synthetic and ineligible for physical qualification")
    frames = offscreen.get("frames")
    if not isinstance(frames, list) or len(frames) != 2:
        raise ValueError("missing offscreen frame measurements")
    expected = ((320, 180, render["binary"]), (256, 144, resize["binary"]["frame"]))
    for sequence, (frame, (width, height, pixels)) in enumerate(zip(frames, expected), start=1):
        if (not isinstance(frame, dict) or type(frame.get("sequence")) is not int or frame["sequence"] != sequence
                or (frame.get("width"), frame.get("height")) != (width, height)
                or frame.get("bgra8SHA256") != pixels["readbackSHA256"]
                or not isinstance(frame.get("rgba8SHA256"), str)
                or re.fullmatch(r"[0-9a-f]{64}", frame["rgba8SHA256"]) is None):
            raise ValueError("offscreen timing does not match the expected binary readback")
        for key in ("cpuEncodeAndSubmitMilliseconds", "gpuCommandMilliseconds"):
            value = frame.get(key)
            if type(value) not in (float, int) or not 0 < value < float("inf"):
                raise ValueError(f"missing or invalid offscreen {key}")
        metal_bytes = frame.get("metalDeviceAllocatedBytesAfterCompletion")
        if type(metal_bytes) is not int or metal_bytes < 0:
            raise ValueError("missing or invalid offscreen Metal device allocation reading")


def require_revision(declared: str, actual: str, source: str) -> None:
    if re.fullmatch(r"[0-9a-f]{40}", declared) is None:
        raise SystemExit("Declared engine revision must be a full 40-character lowercase Git commit.")
    if declared != actual:
        raise SystemExit(f"Declared engine revision {declared} does not match {source} {actual}.")


def stage_exact_engine(directory: Path, revision: str) -> str:
    archive = directory.parent / "engine-source.tar"
    subprocess.run(["git", "archive", "--format=tar", f"--output={archive}", revision], cwd=ROOT, check=True)
    with archive.open("rb") as data:
        result = subprocess.run(["git", "get-tar-commit-id"], stdin=data, capture_output=True, check=True)
    require_revision(revision, result.stdout.decode("ascii").strip(), "staged archive commit")
    digest = hashlib.sha256(archive.read_bytes()).hexdigest()
    directory.mkdir()
    subprocess.run(["tar", "-xf", str(archive), "-C", str(directory)], check=True)
    archive.unlink()
    return digest


def verify_resolved_engine(package: Path, directory: Path, disable_swiftpm_sandbox: bool,
                           environment: dict) -> str:
    command = ["swift", "package"]
    if disable_swiftpm_sandbox:
        command.append("--disable-sandbox")
    command.extend(["--package-path", str(package), "show-dependencies", "--format", "json"])
    result = subprocess.run(command, check=False, capture_output=True, text=True, env=environment)
    if result.returncode != 0:
        raise SystemExit(f"SwiftPM could not resolve the candidate consumer graph:\n{result.stderr.strip()}")
    try:
        graph = json.loads(result.stdout)
        [engine] = graph["dependencies"]
        if (Path(graph["path"]).resolve(strict=True) != package.resolve(strict=True)
                or engine["name"] != "AegisEngine"
                or engine["identity"] not in ("candidate-engine", "aegis-engine")
                or Path(engine["path"]).resolve(strict=True) != directory.resolve(strict=True)):
            raise ValueError("direct engine dependency does not resolve to the staged package")
        return engine["identity"]
    except (KeyError, TypeError, ValueError, OSError) as error:
        raise SystemExit(f"Candidate engine dependency was not verified: {error}") from error


def validate_loaded_mesh(report: dict, expected: str) -> None:
    if not isinstance(report, dict) or report.get("meshSHA256") != expected:
        raise TechniqueEvidenceError("the decoded mesh does not match the staged fixture")


def run_measured_scene(package: Path, build: list[str], environment: dict):
    # Run the exact executable we hash. Both compact and diagnostic modes
    # share the same deadline and bounded pipe, independent of build time.
    result = subprocess.run(build, env=environment, capture_output=True, text=True)
    if result.returncode:
        raise SystemExit(f"Candidate scene build failed:\n{result.stderr[-4096:]}")
    binary = (package / ".build/debug/SceneDocumentConsumer").resolve(strict=True)
    if not binary.is_relative_to(package / ".build") or not binary.is_file() or not 0 < binary.stat().st_size <= 128 << 20:
        raise SystemExit("Expected a bounded SwiftPM scene executable inside the candidate package.")
    digest = hashlib.sha256()
    with binary.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1 << 20), b""):
            digest.update(chunk)
    with tempfile.TemporaryFile() as diagnostics:
        start = time.monotonic_ns()
        try:
            output = run_phase("candidate scene", ["/usr/bin/time", "-l", binary], cwd=package,
                               env=environment, timeout=120, capture_stdout=True, max_stdout_bytes=1 << 20,
                               stderr_target=diagnostics, quiet=True)
        except PhaseError as error:
            diagnostics.seek(0)
            raise SystemExit(f"Candidate scene failed: {error}\n{diagnostics.read(4096).decode(errors='replace')}") from error
        elapsed = time.monotonic_ns() - start
        diagnostics.seek(0)
        rss = re.search(rb"(\d+)\s+maximum resident set size", diagnostics.read(65_536))
    if not rss or not 0 < int(rss[1]) <= 512 << 20 or not 0 < elapsed <= 120_000_000_000:
        raise SystemExit("Missing or out-of-budget scene process measurement.")
    return output, dict(executableSHA256=digest.hexdigest(), elapsedNanoseconds=elapsed, peakRSSBytes=int(rss[1]))


def run_target(package: Path, target: str, disable_swiftpm_sandbox: bool,
               environment: dict, exact_revision: bool) -> tuple[dict, Optional[dict]]:
    scene = target == "SceneDocumentConsumer"
    command = ["swift", "build" if scene else "run"]
    if disable_swiftpm_sandbox:
        command.append("--disable-sandbox")
    if exact_revision:
        command.append("--force-resolved-versions")
    command.extend(["-c", "debug", "--jobs", "2", "--package-path", str(package)])
    if scene:
        output, measurement = run_measured_scene(package, [*command, "--product", target], environment)
    else:
        result = subprocess.run([*command, target], capture_output=True, text=True, env=environment)
        if result.returncode:
            raise SystemExit(f"Candidate-checkout consumer {target} build/run failed.\n{result.stderr[-4096:]}")
        output, measurement = result.stdout, None
    try:
        return json.loads(output, object_pairs_hook=unique_fields), measurement
    except ValueError as error:
        raise SystemExit(f"Candidate-checkout consumer {target} emitted invalid JSON: {error}") from error


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--disable-swiftpm-sandbox",
        action="store_true",
        help="Disable SwiftPM's subprocess sandbox for constrained local environments.",
    )
    parser.add_argument(
        "--require-metal",
        action="store_true",
        help="Fail if the candidate scene cannot complete its same-frame Metal readback.",
    )
    parser.add_argument(
        "--engine-revision",
        metavar="FULL_COMMIT",
        help="Verify and build committed engine source. The local macOS release checks pass the checkout HEAD.",
    )
    parser.add_argument(
        "--technique-report", action="store_true",
        help="Require Metal and print a final JSON line with registration decisions and three BGRA readbacks.",
    )
    args = parser.parse_args()
    if args.technique_report:
        args.require_metal = True

    engine_revision = subprocess.run(
        ["git", "rev-parse", "--verify", "HEAD^{commit}"], cwd=ROOT, check=True, capture_output=True, text=True
    ).stdout.strip()
    if re.fullmatch(r"[0-9a-f]{40}", engine_revision) is None:
        raise SystemExit("Candidate engine revision must be a full lowercase SHA.")
    hosted = os.environ.get("GITHUB_ACTIONS") == "true"
    if hosted:
        require_revision(os.environ.get("GITHUB_SHA", ""), engine_revision, "checkout HEAD")
    if args.engine_revision is not None:
        require_revision(args.engine_revision, engine_revision, "checkout HEAD")
    exact_revision = hosted or args.engine_revision is not None

    with tempfile.TemporaryDirectory(prefix="aegis-candidate-consumer-", dir="/private/tmp") as temporary:
        package = Path(temporary)
        engine_directory = package / "candidate-engine"
        if exact_revision:
            archive_sha256 = stage_exact_engine(engine_directory, engine_revision)
        else:
            engine_directory.symlink_to(ROOT, target_is_directory=True)
        fixture_files = {path: (engine_directory / path.relative_to(ROOT)).read_bytes()
                         for path in (SOURCE, SCENE_PROBE_SOURCE, REGISTRATION_SOURCE,
                                      SCENE_PROBE_FIXTURE, SCENE_MESH_FIXTURE, COOK_SOURCE)}
        cook_source = fixture_files[COOK_SOURCE]
        fixture_spec = {
            "fixtureID": CONSUMER_LOD_FIXTURE,
            "sceneSHA256": hashlib.sha256(fixture_files[SCENE_PROBE_FIXTURE]).hexdigest(),
            "meshSHA256": hashlib.sha256(fixture_files[SCENE_MESH_FIXTURE]).hexdigest(),
            "fullMeshSubdivision": "triangle-midpoint-4",
            "lodGeometricErrorMeters": 0.001,
            "maximumProjectedErrorPixels": 64,
            "resolution": [320, 180],
        }
        fixture_sha256 = hashlib.sha256(
            json.dumps(fixture_spec, sort_keys=True, separators=(",", ":")).encode("utf-8")
        ).hexdigest()
        window_fixture_spec = {
            "fixtureID": WINDOW_FIXTURE,
            "sceneSHA256": fixture_spec["sceneSHA256"], "meshSHA256": fixture_spec["meshSHA256"],
            "worldBaseXMeters": 1_000_000_000_000, "segmentLengthMeters": 128, "resolution": [320, 180],
            "renderCases": WINDOW_RENDER_CASES,
        }
        window_fixture_sha256 = hashlib.sha256(
            json.dumps(window_fixture_spec, sort_keys=True, separators=(",", ":")).encode("utf-8")
        ).hexdigest()
        sources = package / "Sources" / "CleanRoomGame"
        sources.mkdir(parents=True)
        sources.joinpath("main.swift").write_bytes(fixture_files[SOURCE])
        scene_sources = package / "Sources" / "SceneDocumentConsumer"
        scene_sources.mkdir(parents=True)
        # Keep this @main source out of main.swift. Swift 6.1 treats executable
        # targets with generated resource accessors differently when both are present.
        scene_sources.joinpath("SceneDocumentConsumer.swift").write_bytes(fixture_files[SCENE_PROBE_SOURCE])
        scene_sources.joinpath(REGISTRATION_SOURCE.name).write_bytes(fixture_files[REGISTRATION_SOURCE])
        scene_sources.joinpath("scene-v1.json").write_bytes(fixture_files[SCENE_PROBE_FIXTURE])
        scene_sources.joinpath("mesh-9.json").write_bytes(fixture_files[SCENE_MESH_FIXTURE])
        scene_sources.joinpath(COOK_SOURCE.name).write_bytes(cook_source)

        package_manifest = f'''// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AegisCandidateConsumer",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(name: "aegis-engine", path: "candidate-engine")
    ],
    targets: [
        .executableTarget(
            name: "CleanRoomGame",
            dependencies: [.product(name: "AegisCore", package: "aegis-engine")]
        ),
        .executableTarget(
            name: "SceneDocumentConsumer",
            dependencies: [
                .product(name: "AegisCore", package: "aegis-engine"),
                .product(name: "AegisAssets", package: "aegis-engine"),
                .product(name: "AegisMetal", package: "aegis-engine")
            ],
            resources: [.copy("scene-v1.json"), .copy("mesh-9.json"), .copy("room-corner.gltf")]
        )
    ]
)
'''
        (package / "Package.swift").write_text(package_manifest, encoding="utf-8")

        environment = os.environ.copy()
        environment["AEGIS_TECHNIQUE_PIXELS"] = "1" if args.technique_report else "0"
        environment["AEGIS_ENGINE_REVISION"] = engine_revision
        environment["AEGIS_CONSUMER_FIXTURE_SHA256"] = fixture_sha256
        environment["AEGIS_WORLD_WINDOW_FIXTURE_SHA256"] = window_fixture_sha256
        if args.disable_swiftpm_sandbox:
            # Keep Clang module-cache writes inside the disposable candidate package.
            module_cache = package / "module-cache"
            module_cache.mkdir()
            environment["CLANG_MODULE_CACHE_PATH"] = str(module_cache)
        if exact_revision:
            identity = verify_resolved_engine(package, engine_directory, args.disable_swiftpm_sandbox, environment)
            print(f"Candidate engine dependency verified: revision={engine_revision} identity={identity} "
                  f"source=git-archive sha256={archive_sha256}", flush=True)
        else:
            print(f"Candidate engine dependency: source=working-tree checkoutHEAD={engine_revision}", flush=True)
        report, _ = run_target(package, "CleanRoomGame", args.disable_swiftpm_sandbox, environment, exact_revision)
        try:
            validate_driving_route(report)
        except ValueError as error:
            raise SystemExit(f"Candidate-checkout route rejected: {error}") from error
        print(
            "Candidate-checkout consumer route passed: "
            f"steps={report['steps']} driving={report['driving']} goalReached={report['goalReached']}"
        )
        scene_report, measurement = run_target(package, "SceneDocumentConsumer", args.disable_swiftpm_sandbox,
                                               environment, exact_revision)
        try:
            validate_loaded_mesh(scene_report, fixture_spec["meshSHA256"])
        except TechniqueEvidenceError as error:
            raise SystemExit(f"Candidate scene fixture rejected: {error}") from error
        if (scene_report.get("schemaVersion") != 3
                or scene_report.get("status") != "completed"
                or scene_report.get("viewCount") != 1
                or scene_report.get("instanceCount") != 1
                or scene_report.get("meshIdentifiers") != [9]
                or scene_report.get("renderMeshCount") != 1
                or scene_report.get("vertexCounts") != [3]):
            raise SystemExit(f"Candidate-checkout scene document did not load as expected: {scene_report}")
        render = scene_report.get("render")
        if not isinstance(render, dict) or not isinstance(render.get("available"), bool):
            raise SystemExit(f"Candidate-checkout scene document did not return a render report: {scene_report}")
        cooked_asset = scene_report.get("cookedAsset")
        try:
            validate_cooked_asset(cooked_asset, engine_revision, fixture_spec["sceneSHA256"], cook_source,
                                  render.get("device") if render["available"] else None)
        except ValueError as error:
            raise SystemExit(f"Candidate-checkout cooked asset evidence failed: {error}") from error
        print(f"Candidate-checkout cooked asset parity: {json.dumps(cooked_asset, sort_keys=True)}")
        synthetic_world = scene_report.get("syntheticWorld")
        expected_centers = [0, 1, 2, 3, 50_000_000, 50_000_001, 999_999_998, 999_999_999]
        if (not isinstance(synthetic_world, dict)
                or synthetic_world.get("totalSegmentCount") != 1_000_000_000
                or synthetic_world.get("segmentLengthMeters") != 128
                or synthetic_world.get("worldExtentMeters") != 128_000_000_000
                or synthetic_world.get("visitedSegmentCenters") != expected_centers
                or synthetic_world.get("maximumActiveSectors") != 3
                or synthetic_world.get("maximumActiveInstances") != 3
                or not isinstance(synthetic_world.get("maximumSnapshotLogicalBytes"), int)
                or synthetic_world["maximumSnapshotLogicalBytes"] <= 0
                or not isinstance(synthetic_world.get("maximumActiveSourceBytes"), int)
                or not 0 < synthetic_world["maximumActiveSourceBytes"] <= 3 * 64 * 1_024
                or synthetic_world.get("activeSourceByteBudget") != 3 * 64 * 1_024
                or not isinstance(synthetic_world.get("maximumActiveLogicalBytes"), int)
                or not 0 < synthetic_world["maximumActiveLogicalBytes"] <= 3 * 1_024 * 1_024
                or synthetic_world.get("activeLogicalByteBudget") != 3 * 1_024 * 1_024
                or not isinstance(synthetic_world.get("sectorLoads"), int)
                or synthetic_world["sectorLoads"] != 12
                or not isinstance(synthetic_world.get("sectorUnloads"), int)
                or synthetic_world["sectorUnloads"] != synthetic_world["sectorLoads"]
                or synthetic_world.get("adjacentActiveSectorsVerified") is not True
                or synthetic_world.get("gameSelectedOriginsVerified") is not True):
            raise SystemExit(f"Candidate-checkout synthetic world consumer failed its active-window checks: {synthetic_world}")
        if args.require_metal and render.get("commandCompleted") is not True:
            raise SystemExit(f"Candidate-checkout Metal frame did not complete as required: {render}")
        if render.get("available"):
            window_render = synthetic_world.get("windowRender")
            if (render.get("commandCompleted") is not True
                    or render.get("width") != 320
                    or render.get("height") != 180
                    or render.get("submittedInstances") != 1
                    or render.get("drawCalls") != 1
                    or not isinstance(render.get("geometryPixelCount"), int)
                    or render["geometryPixelCount"] <= 0
                    or not isinstance(render.get("device"), str)
                    or not render["device"]
                    or not isinstance(render.get("imageChecksum"), str)
                    or re.fullmatch(r"[0-9a-f]{16}", render["imageChecksum"]) is None
                    or not isinstance(render.get("targetAllocatedBytes"), int)
                    or render["targetAllocatedBytes"] <= 0):
                raise SystemExit(f"Candidate-checkout Metal frame report is invalid: {render}")
            try:
                validate_window_render(window_render, engine_revision, window_fixture_sha256, render["device"])
            except ValueError as error:
                raise SystemExit(f"Candidate-checkout world window render is invalid: {error}") from error
            negative_window = copy.deepcopy(window_render)
            negative_window["frames"][-1]["submittedInstances"] = 3
            try:
                validate_window_render(negative_window, engine_revision, window_fixture_sha256, render["device"])
            except ValueError:
                print("Candidate-checkout world window unculled-submission control rejected.")
            else:
                raise SystemExit("Candidate-checkout world window accepted a missing culling effect.")
            print(f"Candidate-checkout world window render passed: {json.dumps(window_render, sort_keys=True)}")
            technique_evidence = render.get("techniqueEvidence")
            try:
                validate_technique_evidence(technique_evidence, engine_revision, fixture_sha256, render["device"],
                                            include_pixels=args.technique_report)
            except TechniqueEvidenceError as error:
                raise SystemExit(f"Candidate-checkout technique evidence is invalid: {error}") from error
            negative = copy.deepcopy(technique_evidence)
            negative["selected"]["rendererObservedTechniqueID"] = CONSUMER_FULL_ID
            try:
                validate_technique_evidence(negative, engine_revision, fixture_sha256, render["device"],
                                            include_pixels=args.technique_report)
            except TechniqueEvidenceError:
                print("Candidate-checkout technique receipt mismatch control rejected.")
            else:
                raise SystemExit("Candidate-checkout technique receipt accepted mismatched renderer execution.")
            denial = copy.deepcopy(technique_evidence)
            denial["registration"]["deniedResidentBytes"] -= 1
            try:
                validate_technique_evidence(denial, engine_revision, fixture_sha256, render["device"],
                                            include_pixels=args.technique_report)
            except TechniqueEvidenceError:
                print("Candidate-checkout in-budget denial control rejected.")
            else:
                raise SystemExit("Candidate-checkout accepted an unsubstantiated capacity denial.")
            print(
                "Candidate-checkout technique receipt passed: "
                f"selected={technique_evidence['selected']['selectedTechniqueID']} "
                f"observed={technique_evidence['selected']['rendererObservedTechniqueID']} "
                f"fallback={technique_evidence['fallback']['selectedTechniqueID']} "
                f"fallbackObserved={technique_evidence['fallback']['rendererObservedTechniqueID']} "
                f"engineRevision={engine_revision} fixtureSHA256={fixture_sha256} "
                "scope=engine_owned_synthetic_candidate_consumer"
            )
        print(
            "Candidate-checkout scene document passed: "
            f"views={scene_report['viewCount']} instances={scene_report['instanceCount']} "
            f"meshIdentifiers={scene_report['meshIdentifiers']} "
            f"renderMeshes={scene_report['renderMeshCount']} vertexCounts={scene_report['vertexCounts']}"
        )
        print(
            "Candidate-checkout synthetic world passed: "
            f"segments={synthetic_world['totalSegmentCount']} "
            f"extentMeters={synthetic_world['worldExtentMeters']} "
            f"maxActive={synthetic_world['maximumActiveSectors']} "
            f"loads={synthetic_world['sectorLoads']} unloads={synthetic_world['sectorUnloads']} "
            f"activeSourceBytes={synthetic_world['maximumActiveSourceBytes']}/"
            f"{synthetic_world['activeSourceByteBudget']} "
            f"activeLogicalBytes={synthetic_world['maximumActiveLogicalBytes']}/"
            f"{synthetic_world['activeLogicalByteBudget']} "
            f"snapshotLogicalBytes={synthetic_world['maximumSnapshotLogicalBytes']}"
        )
        if render.get("available"):
            print(
                "Candidate-checkout Metal frame passed: "
                f"device={render['device']} extent={render['width']}x{render['height']} "
                f"instances={render['submittedInstances']} draws={render['drawCalls']} "
                f"geometryPixels={render['geometryPixelCount']} "
                f"targetBytes={render['targetAllocatedBytes']} checksum={render['imageChecksum']}"
            )
        else:
            if args.require_metal:
                raise SystemExit("Candidate-checkout technique evidence requires a completed Metal readback.")
            print("Candidate-checkout Metal frame skipped: no Metal device is available")

        if args.technique_report:
            packet = dict(schemaVersion=1, source="git-archive" if exact_revision else "working-tree",
                          engineArchiveSHA256=archive_sha256 if exact_revision else None,
                          consumerSourceSHA256=hashlib.sha256(fixture_files[SCENE_PROBE_SOURCE]).hexdigest(),
                          registrationSourceSHA256=hashlib.sha256(fixture_files[REGISTRATION_SOURCE]).hexdigest(),
                          sceneProcess=measurement, fixture=fixture_spec, presentedFrames=0,
                          loadedMeshSHA256=scene_report["meshSHA256"],
                          techniqueEvidence=render["techniqueEvidence"])
            line = json.dumps(packet, separators=(",", ":"), sort_keys=True, allow_nan=False)
            if len(line.encode("utf-8")) > 1 << 20:
                raise SystemExit("Technique evidence exceeds 1 MiB.")
            print(line)


if __name__ == "__main__":
    main()
