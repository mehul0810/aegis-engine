#!/usr/bin/env python3
"""Check that the clean-room example uses an exact remote AEGIS pin and public product."""

import base64
import copy
import hashlib
import json
import re
import runpy
import argparse
import os
import subprocess
import tempfile
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
CONSUMER = ROOT / "Examples" / "CleanRoomGame"
ENGINE_URL = "https://github.com/mehul0810/aegis-engine.git"


def require(condition: bool, message: str) -> None:
    if not condition:
        raise SystemExit(message)


def parsed_dependencies(disable_sandbox: bool) -> list[dict]:
    command = ["swift", "package"]
    if disable_sandbox:
        command.append("--disable-sandbox")
    command.extend(["--package-path", str(CONSUMER), "dump-package"])
    if disable_sandbox:
        # A confined local agent shell may deny writes to the user's default Clang cache.
        with tempfile.TemporaryDirectory(prefix="aegis-clean-room-module-cache-", dir="/private/tmp") as cache:
            environment = os.environ.copy()
            environment["CLANG_MODULE_CACHE_PATH"] = cache
            result = subprocess.run(command, check=False, capture_output=True, text=True, env=environment)
    else:
        result = subprocess.run(command, check=False, capture_output=True, text=True)
    if result.returncode != 0:
        raise SystemExit(f"SwiftPM could not parse the clean-room manifest:\n{result.stderr.strip()}")
    try:
        return json.loads(result.stdout)["dependencies"]
    except (json.JSONDecodeError, KeyError, TypeError) as error:
        raise SystemExit(f"SwiftPM returned an invalid parsed manifest: {error}") from error


def check_route_controls() -> None:
    candidate = runpy.run_path(str(Path(__file__).with_name("run-clean-room-candidate.py")))
    check_technique_controls(candidate)
    validate = candidate["validate_driving_route"]
    try:
        json.loads('{"driving":false,"driving":true}', object_pairs_hook=candidate["unique_fields"])
    except ValueError:
        pass
    else:
        raise SystemExit("Duplicate report fields accepted")
    good = dict(schemaVersion=1, status="completed", steps=417, driving=True, goalReached=True,
                goalZMeters=-20, arrivalStep=208, finalPlayerPosition=[0, 4.525], finalVehiclePosition=[0, -23.65])
    validate(good)
    for change in (dict(schemaVersion=True), dict(steps=417.0), dict(driving=False), dict(goalReached=1),
                   dict(goalZMeters=-15), dict(arrivalStep=58), dict(arrivalStep=418),
                   dict(finalVehiclePosition=[0, 2]), dict(finalVehiclePosition=[1, -23.65]),
                   dict(finalPlayerPosition=[0, float("nan")]), dict(finalVehiclePosition=[-13, 0])):
        try:
            validate({**good, **change})
        except ValueError:
            continue
        raise SystemExit("Contradictory route evidence accepted")


def check_technique_controls(candidate) -> None:
    # A v1 flag-only receipt can have two distinct, valid-looking readbacks.
    # It must not establish that a renderer actually obtained a lease.
    lod, full = candidate["CONSUMER_LOD_ID"], candidate["CONSUMER_FULL_ID"]
    revision, fixture, label = "a" * 40, "b" * 64, "Synthetic Metal device"

    def frame(technique, reason, red, green, digest):
        return dict(selectedTechniqueID=technique, appliedTechniqueID=technique,
                    rendererObservedTechniqueID=technique, selectionReason=reason,
                    redVisiblePixelCount=red, greenVisiblePixelCount=green, readbackSHA256=digest)

    legacy = dict(schemaVersion=1, engineRevision=revision, workloadID=candidate["CONSUMER_LOD_WORKLOAD"],
                  fixtureID=candidate["CONSUMER_LOD_FIXTURE"], fixtureSHA256=fixture, hardwareScopeID=label,
                  evidenceScope="engine_owned_synthetic_candidate_consumer",
                  selected=frame(lod, "preferred_technique_available", 0, 300, "1" * 64),
                  fallback=frame(full, "declared_fallback_selected", 300, 0, "2" * 64),
                  fallbackReason="declared_fallback_selected", unavailableLODResourceRejected=True)
    try:
        candidate["validate_technique_evidence"](legacy, revision, fixture, label)
    except candidate["TechniqueEvidenceError"] as error:
        require("registration" in str(error), "Wrong reason for rejecting missing registration")
    else:
        raise SystemExit("Two readbacks and a flag accepted without any renderer registration proof")

    mesh_digest = "d" * 64
    candidate["validate_loaded_mesh"]({"meshSHA256": mesh_digest}, mesh_digest)
    for wrong in ({}, {"meshSHA256": "e" * 64}):
        try:
            candidate["validate_loaded_mesh"](wrong, mesh_digest)
        except candidate["TechniqueEvidenceError"]:
            continue
        raise SystemExit("Stale or missing bundled mesh digest accepted")

    validate = candidate["validate_technique_evidence"]
    binding = "c" * 64
    scope = hashlib.sha256(f"registration-v1|{revision}|{fixture}|{binding}".encode()).hexdigest()
    limit = 4 << 20
    full_bytes, lod_bytes = 456, 606
    competing = limit - lod_bytes + 1
    admitted = dict(legacy)
    good_frames = []
    for denied in (False, True, False):
        color = b"\0\0\xff\xff" if denied else b"\0\xff\0\xff"
        pixels = color * 300 + bytes(4 * (320 * 180 - 300))
        key = "fallback" if denied else "selected"
        execution = dict(legacy[key], readbackSHA256=hashlib.sha256(pixels).hexdigest())
        admitted[key] = execution

        def decision(requested, fallback, resource):
            return dict(engineRevision=revision, workloadID=legacy["workloadID"], hardwareScopeID=scope,
                        requestedID=requested, selectedID=fallback if denied else requested,
                        reason=execution["selectionReason"],
                        rejections=[{"unavailableResource": {"_0": resource, "_1": "unavailable"}}] if denied else [])

        good_frames.append(dict(
            registration=decision("mesh.full-and-lod", "mesh.full", "registration"),
            draw=decision(lod, full, "consumer-lod-levels"),
            registeredMeshes=1 if denied else 2, rendererBytes=full_bytes if denied else lod_bytes,
            residentBytes=competing + full_bytes if denied else lod_bytes, liveLeases=2 if denied else 1,
            execution=execution.copy(), bgra=base64.b64encode(pixels).decode(),
        ))
    admitted["registration"] = dict(
        schemaVersion=1, deviceBindingSHA256=binding, residentLimit=limit, fullBytes=full_bytes, lodBytes=lod_bytes,
        competingBytes=competing, deniedResidentBytes=limit + 1, peakResidentBytes=competing + full_bytes,
        targetBytes=507904, peakStagingBytes=288, peakEstimatedBytes=competing + full_bytes + 288, peakLeases=3,
        finalBytes=0, finalEstimatedBytes=0, finalLeases=0, elapsedNanoseconds=1_000_000, peakRSSBytes=1 << 24,
        fullSHA256=admitted["fallback"]["readbackSHA256"], lodSHA256=admitted["selected"]["readbackSHA256"],
        refusedContexts=["revision", "workload", "hardware", "api", "device", "format", "queue", "targets", "readback"],
        frames=good_frames,
    )
    validate(admitted, revision, fixture, label, include_pixels=True)
    compact = copy.deepcopy(admitted)
    for sample in compact["registration"]["frames"]:
        del sample["bgra"]
    validate(compact, revision, fixture, label)

    def reject(report, case, include_pixels=True):
        try:
            validate(report, revision, fixture, label, include_pixels=include_pixels)
        except candidate["TechniqueEvidenceError"]:
            return
        raise SystemExit(f"Invalid registration evidence accepted: {case}")

    reject(admitted, "unexpected pixels", False)
    reject(compact, "requested pixels missing")
    for path, value in (
        ("schemaVersion", True), ("engineRevision", "f" * 40), ("fixtureSHA256", "d" * 64),
        ("hardwareScopeID", "different device"), ("unavailableLODResourceRejected", False),
        ("registration.schemaVersion", 1.0), ("registration.fullBytes", 0), ("registration.lodBytes", full_bytes),
        ("registration.deviceBindingSHA256", "a" * 64), ("registration.competingBytes", competing + 1),
        ("registration.deniedResidentBytes", limit), ("registration.peakResidentBytes", limit + 1),
        ("registration.targetBytes", 0), ("registration.peakStagingBytes", 0),
        ("registration.peakEstimatedBytes", 0), ("registration.peakLeases", 1),
        ("registration.finalBytes", 1), ("registration.finalEstimatedBytes", 1), ("registration.finalLeases", False),
        ("registration.elapsedNanoseconds", float("nan")), ("registration.peakRSSBytes", (512 << 20) + 1),
        ("registration.refusedContexts", ["device"]), ("registration.frames", good_frames[:2]),
        ("registration.frames.1", good_frames[0]), ("registration.frames.1.registeredMeshes", True),
        ("registration.frames.1.registration.rejections", []), ("registration.frames.1.liveLeases", 1),
        ("registration.frames.1.residentBytes", full_bytes), ("registration.frames.1.draw.selectedID", lod),
        ("registration.frames.0.registration.hardwareScopeID", label),
        ("registration.frames.0.draw.engineRevision", "e" * 40),
        ("registration.frames.2.registration.selectedID", "mesh.full"),
        ("registration.frames.2.rendererBytes", full_bytes), ("registration.frames.2.execution.redVisiblePixelCount", False),
        ("registration.frames.2.bgra", good_frames[1]["bgra"]), ("registration.frames.2.bgra", "!" * 307200),
        ("registration.frames.0.bgra", "A" * 307201), ("registration.frames.2.bgra", None),
    ):
        bad = copy.deepcopy(admitted)
        parts, row = path.split("."), bad
        for part in parts[:-1]:
            row = row[int(part) if isinstance(row, list) else part]
        row[int(parts[-1]) if isinstance(row, list) else parts[-1]] = value
        reject(bad, path)
    wrong_count = copy.deepcopy(admitted)
    wrong_count["fallback"]["redVisiblePixelCount"] = 301
    wrong_count["registration"]["frames"][1]["execution"]["redVisiblePixelCount"] = 301
    reject(wrong_count, "color totals contradict pixels")


def main() -> None:
    check_route_controls()
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--disable-swiftpm-sandbox",
        action="store_true",
        help="Disable SwiftPM's manifest subprocess sandbox for constrained local environments.",
    )
    args = parser.parse_args()

    manifest = (CONSUMER / "Package.swift").read_text(encoding="utf-8")
    root_manifest = (ROOT / "Package.swift").read_text(encoding="utf-8")
    source = (CONSUMER / "Sources" / "CleanRoomGame" / "main.swift").read_text(encoding="utf-8")
    resolved = json.loads((CONSUMER / "Package.resolved").read_text(encoding="utf-8"))
    validator = runpy.run_path(str(ROOT / "Scripts/validate-capabilities.py"))
    capabilities, error = validator["load_registry"]()
    require(error is None and not validator["validate_document"](capabilities), "Invalid capability index.")

    revisions = re.findall(r'revision:\s*"([0-9a-f]{40})"', manifest)
    require(len(revisions) == 1, "Clean-room package must contain one exact 40-character AEGIS revision pin.")
    require(ENGINE_URL in manifest, "Clean-room package must use the repository's canonical GitHub URL.")
    require(".package(path:" not in manifest and ".package(path: " not in manifest,
            "Local path dependencies are not valid clean-room consumer evidence.")
    require('.product(name: "AegisCore", package: "aegis-engine")' in manifest,
            "Clean-room package must import the public AegisCore product.")
    require(re.search(r'\.library\(name:\s*"AegisCore"', root_manifest) is not None,
            "Root SwiftPM manifest no longer exposes the AegisCore product.")
    require("import AegisCore" in source and "goalReached" in source,
            "Consumer route must use AegisCore and report a checked game outcome.")

    pins = [pin for pin in resolved.get("pins", [])
            if pin.get("identity") == "aegis-engine" and pin.get("location") == ENGINE_URL]
    require(len(pins) == 1, "Package.resolved must contain exactly one AEGIS remote pin.")
    require(pins[0].get("state", {}).get("revision") == revisions[0],
            "Package.resolved revision does not match the manifest's exact AEGIS pin.")

    dependencies = parsed_dependencies(args.disable_swiftpm_sandbox)
    require(len(dependencies) == 1, "Parsed clean-room manifest must have exactly one dependency.")
    dependency = dependencies[0]
    source_control = dependency.get("sourceControl", [])
    require(len(source_control) == 1 and "fileSystem" not in dependency,
            "Parsed clean-room manifest must use one remote source-control dependency and no local paths.")
    source = source_control[0]
    remote_locations = source.get("location", {}).get("remote", [])
    require(len(remote_locations) == 1 and remote_locations[0].get("urlString") == ENGINE_URL,
            "Parsed source-control dependency does not use the canonical AEGIS GitHub URL.")
    requirement = source.get("requirement", {})
    require(requirement == {"revision": [revisions[0]]},
            "Parsed AEGIS dependency must use the exact revision pin, not a range, branch, or tag.")
    require(source.get("identity") == "aegis-engine",
            "Parsed AEGIS dependency identity changed unexpectedly.")

    entries = {entry["id"]: entry for entry in capabilities["capabilities"]}
    external = entries.get("external_game_consumer")
    require(external is not None, "The capability index does not describe external_game_consumer.")
    require("Examples/CleanRoomGame/Package.swift" in external.get("evidence", []),
            "The external-game capability must link to this consumer fixture.")
    print(f"Clean-room consumer pin verified: {revisions[0]}")
    print(f"Capability registry: {external['summary']}")


if __name__ == "__main__":
    main()
