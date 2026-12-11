#!/usr/bin/env python3
"""Validate synthetic LOD benchmark evidence or compare two saved runs."""

from __future__ import annotations

import argparse
import copy
import hashlib
import json
import math
import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

PREFIX = "Technique evidence: "
PACKET_LINE = re.compile(r"^(?:\d{4}-\d{2}-\d{2}T\S+Z )?" + re.escape(PREFIX))
FIXTURE_ID = "scene-snapshot-lod-synthetic-v1"
WORKLOAD_ID = "scene.snapshot.lod.synthetic.v1"
LOD_ID = "scene.snapshot.lod.screen-space"
FULL_ID = "scene.snapshot.full-detail"
SHA256 = re.compile(r"[0-9a-f]{64}")
REVISION = re.compile(r"[0-9a-f]{40}")
INSTANCE_TIERS = (256, 1024, 4096)
TIMING_PATHS = ("fullDetail", "lod")
TIMING_METRICS = ("cpuEncodeMs", "gpuMs", "serialWallMs")
WARMUP_PAIRS = 5
MEASURED_PAIRS = 30
TIMING_PROTOCOL = "scene-snapshot-lod-serial-timing-v1"
RUNNER_CLASS = re.compile(r"(?:github-hosted|physical|virtual):[a-zA-Z0-9][a-zA-Z0-9._:-]{0,63}")
MAX_LOG_BYTES = 2 * 1024 * 1024


class EvidenceError(ValueError):
    pass


def validate_packet(packet: dict, expected_revision: str) -> None:
    if not isinstance(packet, dict) or type(packet.get("schemaVersion")) is not int or packet["schemaVersion"] != 1:
        raise EvidenceError("unsupported evidence schema")
    if packet.get("engineRevision") != expected_revision or not REVISION.fullmatch(expected_revision):
        raise EvidenceError("evidence revision does not match the tested checkout")
    if packet.get("workloadID") != WORKLOAD_ID or packet.get("fixtureID") != FIXTURE_ID:
        raise EvidenceError("unexpected workload or fixture identity")
    if type(packet.get("instanceCount")) is not int or packet["instanceCount"] not in INSTANCE_TIERS:
        raise EvidenceError("unexpected LOD instance tier")
    if not isinstance(packet.get("fixtureSHA256"), str) or not SHA256.fullmatch(packet["fixtureSHA256"]):
        raise EvidenceError("fixture digest is missing or malformed")
    if packet.get("qualification") != "qualified" or packet.get("result") != "passed":
        raise EvidenceError("selected technique is not qualified or the workload failed")
    if packet.get("qualificationScope") != "synthetic_workload_only":
        raise EvidenceError("qualification scope is missing or too broad")
    if packet.get("selectedTechniqueID") != LOD_ID:
        raise EvidenceError("qualified LOD technique was not selected")
    if packet.get("appliedTechniqueID") != packet.get("selectedTechniqueID"):
        raise EvidenceError("selected technique does not match the path applied to the renderer")
    if packet.get("rendererObservedTechniqueID") != packet.get("selectedTechniqueID"):
        raise EvidenceError("renderer submissions do not match the selected technique")
    if not isinstance(packet.get("hardwareScopeID"), str) or not packet["hardwareScopeID"].strip():
        raise EvidenceError("renderer device identity is missing")
    resolution = packet.get("resolution")
    if (not isinstance(resolution, dict) or type(resolution.get("width")) is not int
            or type(resolution.get("height")) is not int or (resolution["width"], resolution["height"]) != (1280, 720)):
        raise EvidenceError("unexpected offscreen resolution")
    evidence = packet.get("rendererEvidence")
    if not isinstance(evidence, dict):
        raise EvidenceError("renderer evidence is missing")
    if not isinstance(evidence.get("readbackSHA256"), str) or not SHA256.fullmatch(evidence["readbackSHA256"]):
        raise EvidenceError("readback digest is missing or malformed")
    if evidence.get("matchesFullDetailReadback") is not True:
        raise EvidenceError("selected output did not match the full-detail reference")
    if any(type(evidence.get(key)) is not int or evidence[key] <= 100
           for key in ("redVisiblePixels", "greenVisiblePixels")):
        raise EvidenceError("readback did not contain both expected visible layers")
    full = evidence.get("fullDetailSubmittedTrianglesPerView")
    selected = evidence.get("selectedSubmittedTrianglesPerView")
    if not isinstance(full, int) or not isinstance(selected, int) or not 0 < selected < full:
        raise EvidenceError("renderer submissions did not demonstrate LOD reduction")
    if evidence.get("drawCallsPerView") != 1:
        raise EvidenceError("unexpected draw count")
    repeated = packet.get("repeatedFrameEvidence")
    if not isinstance(repeated, dict) or repeated.get("submissionMode") != "serial_wait_and_readback":
        raise EvidenceError("repeated-frame submission mode is missing")
    if repeated.get("sampleCount") != 4:
        raise EvidenceError("repeated-frame sample count is missing or unexpected")
    target_resources = repeated.get("targetResourceEvidence")
    if not isinstance(target_resources, dict):
        raise EvidenceError("repeated-frame target resource evidence is missing")
    if target_resources.get("targetKind") != "two_color_two_depth_metal_textures":
        raise EvidenceError("repeated-frame target fixture is unexpected")
    if target_resources.get("accountingKind") != "metal_texture_allocated_size":
        raise EvidenceError("repeated-frame target accounting scope is missing")
    allocated_bytes = target_resources.get("allocatedBytes")
    if type(allocated_bytes) is not int or allocated_bytes <= 0:
        raise EvidenceError("repeated-frame target allocation observation is missing")
    if target_resources.get("sameTargetPoolReusedAcrossFrames") is not True:
        raise EvidenceError("repeated frames did not reuse the same target pool")
    frames = repeated.get("frames")
    if not isinstance(frames, list) or len(frames) != 4:
        raise EvidenceError("repeated-frame trace is incomplete")
    identifiers = []
    for frame in frames:
        if not isinstance(frame, dict):
            raise EvidenceError("repeated-frame trace row is malformed")
        frame_id = frame.get("frameIdentifier")
        if type(frame_id) is not int or frame_id < 0:
            raise EvidenceError("repeated-frame identifier is missing")
        identifiers.append(frame_id)
        if frame.get("completionStatus") != "completed":
            raise EvidenceError("repeated renderer frame did not complete")
        if frame.get("selectedTechniqueID") != LOD_ID or frame.get("rendererObservedTechniqueID") != LOD_ID:
            raise EvidenceError("repeated renderer frame did not execute the selected LOD path")
        if frame.get("submittedTrianglesPerView") != selected:
            raise EvidenceError("repeated-frame renderer submissions differ from selected LOD")
        if not isinstance(frame.get("readbackSHA256"), str) or not SHA256.fullmatch(frame["readbackSHA256"]):
            raise EvidenceError("repeated-frame readback digest is missing or malformed")
        if frame.get("readbackSHA256") != evidence["readbackSHA256"] or frame.get("matchesSelectedReadback") is not True:
            raise EvidenceError("repeated-frame output differs from the selected reference")
    if identifiers != sorted(set(identifiers)):
        raise EvidenceError("repeated-frame identifiers are not unique and ordered")
    measurement = packet.get("qualificationEvidence")
    if not isinstance(measurement, dict) or measurement.get("unit") != "submitted_triangles_per_view":
        raise EvidenceError("selector evidence does not name the renderer measurement")
    if measurement.get("cost") != selected or measurement.get("benefit") != full - selected:
        raise EvidenceError("selector evidence does not match observed renderer submissions")
    residency = packet.get("residencyEvidence")
    if not isinstance(residency, dict) or residency.get("accountingKind") != "caller_estimated_synthetic_index_bytes":
        raise EvidenceError("synthetic residency accounting scope is missing")
    charge = residency.get("residentEstimateBytes")
    if not isinstance(charge, int) or charge <= 0:
        raise EvidenceError("resident estimate is missing or invalid")
    if residency.get("residentBytesDuringSelectedRender") != charge or residency.get("peakEstimatedBytes") != charge:
        raise EvidenceError("residency ledger does not match its admitted estimate")
    if residency.get("overBudgetAdmissionRejected") is not True:
        raise EvidenceError("over-budget residency admission was not rejected")
    if residency.get("overBudgetFallbackTechniqueID") != FULL_ID:
        raise EvidenceError("over-budget selection did not fall back to full detail")
    if residency.get("fallbackRendererObservedTechniqueID") != FULL_ID:
        raise EvidenceError("over-budget fallback was not observed on the renderer")
    if residency.get("fallbackSubmittedTrianglesPerView") != full:
        raise EvidenceError("fallback renderer submissions do not match the full-detail reference")
    if residency.get("fallbackMatchesFullDetailReadback") is not True:
        raise EvidenceError("fallback renderer readback does not match the full-detail reference")
    if residency.get("admissionRecoveredAfterRelease") is not True:
        raise EvidenceError("residency admission did not recover after release")
    if residency.get("recoveredTechniqueID") != LOD_ID or residency.get("recoveredRendererObservedTechniqueID") != LOD_ID:
        raise EvidenceError("recovered LOD was not observed on the renderer")
    if residency.get("recoveredSubmittedTrianglesPerView") != selected:
        raise EvidenceError("recovered renderer submissions do not match the selected LOD")
    if residency.get("recoveredMatchesLODReadback") is not True:
        raise EvidenceError("recovered LOD renderer readback does not match the selected LOD")
    if (residency.get("residentBytesDuringFallbackRender") != charge
            or residency.get("residentBytesDuringRecoveryRender") != charge):
        raise EvidenceError("fallback or recovered renderer ran without its expected residency charge")
    if residency.get("currentEstimatedBytesAfterRelease") != 0:
        raise EvidenceError("recovered LOD admission or release accounting is inconsistent")
    controls = packet.get("negativeControls")
    if not isinstance(controls, dict) or controls.get("unqualifiedTechniqueFellBack") is not True:
        raise EvidenceError("unqualified selection did not fail safe")
    if controls.get("selectedRendererMismatchRejected") is not True:
        raise EvidenceError("selected/observed mismatch control did not reject")
    if controls.get("fallbackWithoutRendererExecutionRejected") is not True:
        raise EvidenceError("a claimed fallback without renderer evidence was not rejected")
    if controls.get("fallbackRendererExecutionConfirmed") is not True:
        raise EvidenceError("fallback renderer execution was not confirmed")
    if controls.get("recoveredRendererExecutionConfirmed") is not True:
        raise EvidenceError("recovered renderer execution was not confirmed")
    validate_timing_evidence(packet.get("timingEvidence"))


def validate_timing_evidence(evidence: dict) -> None:
    if (not isinstance(evidence, dict) or type(evidence.get("warmupPairCount")) is not int
            or evidence["warmupPairCount"] != WARMUP_PAIRS):
        raise EvidenceError("timing evidence or warmup count is missing")
    os_version = evidence.get("operatingSystem")
    if not isinstance(os_version, str) or not os_version.strip():
        raise EvidenceError("timing operating system is missing")
    pairs = evidence.get("pairs")
    if not isinstance(pairs, list) or len(pairs) != MEASURED_PAIRS:
        raise EvidenceError("timing pair trace is incomplete")
    for index, pair in enumerate(pairs):
        first_path = "lod" if (index + WARMUP_PAIRS) % 2 else "fullDetail"
        if (not isinstance(pair, dict) or type(pair.get("pairIndex")) is not int
                or pair["pairIndex"] != index or pair.get("firstPath") != first_path):
            raise EvidenceError(f"timing pair {index} has the wrong index or execution order")
        for path in TIMING_PATHS:
            sample = pair.get(path)
            if not isinstance(sample, dict):
                raise EvidenceError(f"invalid timing sample for pair {index}, {path}")
            for metric in TIMING_METRICS:
                if metric not in sample or sample[metric] is None:
                    raise EvidenceError(f"missing timing measurement for pair {index}, {path}.{metric}")
                value = sample[metric]
                if (type(value) not in (int, float) or not 0 <= value <= sys.float_info.max
                        or (metric != "cpuEncodeMs" and value == 0)):
                    raise EvidenceError(f"invalid timing sample for pair {index}, {path}.{metric}")


def timing_percentiles(sorted_values: list) -> tuple[float, float]:
    count = len(sorted_values)
    return sorted_values[math.ceil(count * 0.5) - 1], sorted_values[math.ceil(count * 0.95) - 1]


def paired_timing_summary(pairs: list) -> dict:
    summary = {}
    for metric in TIMING_METRICS:
        deltas = sorted(pair["lod"][metric] - pair["fullDetail"][metric] for pair in pairs)
        summary[metric] = (*timing_percentiles(deltas), sum(delta < 0 for delta in deltas))
    return summary


def paired_timing_report(pairs: list) -> list[str]:
    lod_first = [pair for pair in pairs if pair["firstPath"] == "lod"]
    full_first = [pair for pair in pairs if pair["firstPath"] == "fullDetail"]
    lod_first_summary = paired_timing_summary(lod_first)
    full_first_summary = paired_timing_summary(full_first)
    lines = []
    for metric, (p50, p95, wins) in paired_timing_summary(pairs).items():
        lines.append(f"  {metric}: p50 {p50:+.4f}, p95 {p95:+.4f}, LOD faster in {wins}/{len(pairs)} pairs")
        lod_p50, _, lod_wins = lod_first_summary[metric]
        full_p50, _, full_wins = full_first_summary[metric]
        direction = ""
        if lod_p50 < 0 < full_p50 or full_p50 < 0 < lod_p50:
            direction = " (p50 direction reverses by order)"
        lines.append(
            f"    {metric} by execution order: LOD first p50 {lod_p50:+.4f}, LOD faster in {lod_wins}/{len(lod_first)}"
            f" | full detail first p50 {full_p50:+.4f}, LOD faster in {full_wins}/{len(full_first)}{direction}"
        )
    return lines


def canonical_sha256(packet: dict) -> str:
    encoded = json.dumps(packet, allow_nan=False, sort_keys=True, separators=(",", ":")).encode("utf-8")
    return hashlib.sha256(encoded).hexdigest()


def validated_run(log: str, expected_revision: str | None = None) -> list[dict]:
    packets = [json.loads(line[match.end():]) for line in log.splitlines()
               if (match := PACKET_LINE.match(line))]
    if len(packets) != len(INSTANCE_TIERS):
        raise EvidenceError(f"expected {len(INSTANCE_TIERS)} ordered LOD tier packets, got {len(packets)}")
    if expected_revision is None and isinstance(packets[0], dict):
        expected_revision = packets[0].get("engineRevision")
    if not isinstance(expected_revision, str) or not REVISION.fullmatch(expected_revision):
        raise EvidenceError("missing or invalid run revision")
    for packet in packets:
        validate_packet(packet, expected_revision)
    if tuple(packet["instanceCount"] for packet in packets) != INSTANCE_TIERS:
        raise EvidenceError(f"expected one evidence packet per ordered LOD tier {INSTANCE_TIERS}")
    return packets


def read_saved_run(file: Path) -> tuple[list[dict], str]:
    with file.open("rb") as handle:
        raw = handle.read(MAX_LOG_BYTES + 1)
    if len(raw) > MAX_LOG_BYTES:
        raise EvidenceError(f"{file}: benchmark log exceeds 2 MiB")
    try:
        return validated_run(raw.decode("utf-8")), hashlib.sha256(raw).hexdigest()
    except ValueError as error:
        raise EvidenceError(f"{file}: {error}") from error


def comparison_context(packets: list[dict]) -> dict:
    context = {}
    for packet in packets:
        timing = packet["timingEvidence"]
        if timing.get("protocolID") != TIMING_PROTOCOL:
            raise EvidenceError("missing or unsupported timing protocol")
        runner = timing.get("runnerClass")
        if not isinstance(runner, str) or not RUNNER_CLASS.fullmatch(runner):
            raise EvidenceError("missing or invalid runner class recorded at capture")
        build = timing.get("buildConfiguration")
        if build not in ("debug", "release"):
            raise EvidenceError("missing or invalid build configuration")
        current = {"runner class": runner, "Metal device": packet["hardwareScopeID"],
                   "operating system": timing["operatingSystem"], "build configuration": build}
        if context and current != context:
            raise EvidenceError("runner, device, OS, or build differs between tiers in one run")
        context = current
    return context


def validate_comparability(baseline: list[dict], candidate: list[dict]) -> None:
    baseline_context = comparison_context(baseline)
    candidate_context = comparison_context(candidate)
    for field in baseline_context:
        if baseline_context[field] != candidate_context[field]:
            raise EvidenceError(f"{field} differs between runs")
    for before, after in zip(baseline, candidate):
        tier = before["instanceCount"]
        if before["fixtureSHA256"] != after["fixtureSHA256"]:
            raise EvidenceError(f"fixture digest differs at the {tier}-instance tier")
        for key in ("fullDetailSubmittedTrianglesPerView", "selectedSubmittedTrianglesPerView", "drawCallsPerView"):
            if before["rendererEvidence"][key] != after["rendererEvidence"][key]:
                raise EvidenceError(f"renderer workload differs at the {tier}-instance tier")


def paired_sample_values(packet: dict) -> list[tuple]:
    # Keep both paths in each tuple so sorting preserves the measurements made together.
    return sorted(tuple(pair[path][metric] for path in TIMING_PATHS for metric in TIMING_METRICS)
                  for pair in packet["timingEvidence"]["pairs"])


def comparison_tiers(baseline: list[dict], candidate: list[dict]) -> list[dict]:
    tiers = []
    for before, after in zip(baseline, candidate):
        measurements = []
        for path in TIMING_PATHS:
            for metric in TIMING_METRICS:
                base = timing_percentiles(sorted(
                    pair[path][metric] for pair in before["timingEvidence"]["pairs"]))
                cand = timing_percentiles(sorted(
                    pair[path][metric] for pair in after["timingEvidence"]["pairs"]))
                measurements.append({
                    "path": path,
                    "metric": metric,
                    **{name: {"baseline": first, "candidate": second, "delta": second - first}
                       for name, first, second in zip(("p50", "p95"), base, cand)},
                })
        tiers.append({"instanceCount": before["instanceCount"], "resolution": before["resolution"],
                      "fixtureSHA256": before["fixtureSHA256"], "measurements": measurements})
    return tiers


def write_comparison_receipt(file: Path, receipt: dict) -> None:
    encoded = json.dumps(receipt, allow_nan=False, indent=2, sort_keys=True) + "\n"
    # Place the completed file at its destination without replacing an existing path.
    with tempfile.TemporaryDirectory(prefix=".aegis-lod-receipt-", dir=file.parent) as directory:
        staged = Path(directory, "receipt.json")
        staged.write_text(encoded, encoding="utf-8")
        os.link(staged, file)


def compare_saved_runs(baseline_file: Path, candidate_file: Path, receipt_file: Path | None = None,
                       *, require_distinct_timings: bool = False) -> int:
    baseline, baseline_digest = read_saved_run(baseline_file)
    candidate, candidate_digest = read_saved_run(candidate_file)
    baseline_revision = baseline[0]["engineRevision"]
    candidate_revision = candidate[0]["engineRevision"]
    receipt = {
        "kind": "aegis-lod-comparison",
        "schemaVersion": 1,
        "workloadID": WORKLOAD_ID,
        "unit": "milliseconds",
        "percentileMethod": "nearest_rank",
        "deltaConvention": "candidate_minus_baseline",
        "baseline": {"engineRevision": baseline_revision, "captureSHA256": baseline_digest},
        "candidate": {"engineRevision": candidate_revision, "captureSHA256": candidate_digest},
    }
    try:
        validate_comparability(baseline, candidate)
    except EvidenceError as error:
        if receipt_file is not None:
            receipt["compatibility"] = {"verdict": "incompatible", "reason": str(error)}
            write_comparison_receipt(receipt_file, receipt)
        raise

    receipt["compatibility"] = {"verdict": "comparable"}
    if require_distinct_timings:
        identical_tiers = [before["instanceCount"] for before, after in zip(baseline, candidate)
                           if paired_sample_values(before) == paired_sample_values(after)]
        receipt["distinctTimingCheck"] = {"verdict": "rejected" if identical_tiers else "passed",
                                          "identicalInstanceTiers": identical_tiers}
        if identical_tiers:
            if receipt_file is not None:
                write_comparison_receipt(receipt_file, receipt)
            tiers = ", ".join(map(str, identical_tiers))
            raise EvidenceError(f"identical measured timing samples at instance tiers {tiers}")

    tiers = comparison_tiers(baseline, candidate)
    if receipt_file is not None:
        receipt["timingProtocol"] = TIMING_PROTOCOL
        receipt["measuredPairsPerTier"] = MEASURED_PAIRS
        receipt["tiers"] = tiers
        write_comparison_receipt(receipt_file, receipt)
    print(f"Baseline {baseline_revision} → candidate {candidate_revision}")
    print("Offscreen timings in milliseconds (baseline → candidate)")
    for tier in tiers:
        print(f"{tier['instanceCount']} instances")
        for row in tier["measurements"]:
            p50, p95 = row["p50"], row["p95"]
            print(f"  {row['path']} {row['metric']}: p50 {p50['baseline']:.4f} → {p50['candidate']:.4f}, "
                  f"p95 {p95['baseline']:.4f} → {p95['candidate']:.4f}")
    return 0


class EvidenceValidationTests(unittest.TestCase):
    def packet(self) -> dict:
        return {
            "schemaVersion": 1,
            "engineRevision": "a" * 40,
            "workloadID": WORKLOAD_ID,
            "fixtureID": FIXTURE_ID,
            "fixtureSHA256": "b" * 64,
            "hardwareScopeID": "Synthetic Metal test device",
            "instanceCount": 256,
            "resolution": {"width": 1280, "height": 720},
            "selectedTechniqueID": LOD_ID,
            "appliedTechniqueID": LOD_ID,
            "rendererObservedTechniqueID": LOD_ID,
            "qualification": "qualified",
            "qualificationScope": "synthetic_workload_only",
            "qualificationEvidence": {
                "cost": 2,
                "benefit": 298,
                "unit": "submitted_triangles_per_view",
            },
            "residencyEvidence": {
                "accountingKind": "caller_estimated_synthetic_index_bytes",
                "residentEstimateBytes": 8,
                "residentBytesDuringSelectedRender": 8,
                "peakEstimatedBytes": 8,
                "overBudgetAdmissionRejected": True,
                "overBudgetFallbackTechniqueID": FULL_ID,
                "fallbackRendererObservedTechniqueID": FULL_ID,
                "fallbackSubmittedTrianglesPerView": 300,
                "fallbackMatchesFullDetailReadback": True,
                "admissionRecoveredAfterRelease": True,
                "recoveredTechniqueID": LOD_ID,
                "recoveredRendererObservedTechniqueID": LOD_ID,
                "recoveredSubmittedTrianglesPerView": 2,
                "recoveredMatchesLODReadback": True,
                "residentBytesDuringFallbackRender": 8,
                "residentBytesDuringRecoveryRender": 8,
                "currentEstimatedBytesAfterRelease": 0,
            },
            "rendererEvidence": {
                "readbackSHA256": "c" * 64,
                "matchesFullDetailReadback": True,
                "redVisiblePixels": 150,
                "greenVisiblePixels": 160,
                "fullDetailSubmittedTrianglesPerView": 300,
                "selectedSubmittedTrianglesPerView": 2,
                "drawCallsPerView": 1,
            },
            "repeatedFrameEvidence": {
                "sampleCount": 4,
                "submissionMode": "serial_wait_and_readback",
                "targetResourceEvidence": {
                    "targetKind": "two_color_two_depth_metal_textures",
                    "accountingKind": "metal_texture_allocated_size",
                    "allocatedBytes": 1024,
                    "sameTargetPoolReusedAcrossFrames": True,
                },
                "frames": [
                    {
                        "frameIdentifier": 40000 + index,
                        "completionStatus": "completed",
                        "selectedTechniqueID": LOD_ID,
                        "rendererObservedTechniqueID": LOD_ID,
                        "submittedTrianglesPerView": 2,
                        "readbackSHA256": "c" * 64,
                        "matchesSelectedReadback": True,
                    }
                    for index in range(4)
                ],
            },
            "negativeControls": {
                "unqualifiedTechniqueFellBack": True,
                "selectedRendererMismatchRejected": True,
                "fallbackWithoutRendererExecutionRejected": True,
                "fallbackRendererExecutionConfirmed": True,
                "recoveredRendererExecutionConfirmed": True,
            },
            "timingEvidence": {
                "protocolID": TIMING_PROTOCOL,
                "buildConfiguration": "release",
                "operatingSystem": "Synthetic OS",
                "runnerClass": "virtual:synthetic-arm64",
                "warmupPairCount": 5,
                "pairs": [
                    {
                        "pairIndex": index,
                        "firstPath": "lod" if index % 2 == 0 else "fullDetail",
                        "fullDetail": {"cpuEncodeMs": 2.0, "gpuMs": 4.0 + index, "serialWallMs": 40.0 + index},
                        "lod": {"cpuEncodeMs": 3.0, "gpuMs": (8.0 if index < 2 else 2.0) + index,
                                "serialWallMs": 40.0 + index},
                    }
                    for index in range(30)
                ],
            },
            "result": "passed",
        }

    def test_accepts_revision_bound_positive_packet(self):
        packet = self.packet()
        validate_packet(packet, "a" * 40)
        self.assertEqual(len(canonical_sha256(packet)), 64)

    def test_reports_signed_pair_percentiles_and_lod_wins(self):
        # Separate path percentiles imply a -2 ms GPU p95 change, hiding two slower pairs.
        summary = paired_timing_summary(self.packet()["timingEvidence"]["pairs"])
        self.assertEqual(summary, {
            "cpuEncodeMs": (1.0, 1.0, 0),
            "gpuMs": (-2.0, 4.0, 28),
            "serialWallMs": (0.0, 0.0, 0),
        })

    def test_order_split_surfaces_a_reversal_hidden_by_pooled_p50(self):
        packet = self.packet()
        pairs = packet["timingEvidence"]["pairs"]
        for index, pair in enumerate(pairs):
            pair["lod"]["gpuMs"] = pair["fullDetail"]["gpuMs"] + (-2 if index % 2 == 0 else 2)
        validate_packet(packet, "a" * 40)
        lines = paired_timing_report(pairs)
        self.assertIn("  gpuMs: p50 -2.0000, p95 +2.0000, LOD faster in 15/30 pairs", lines)
        self.assertIn("    gpuMs by execution order: LOD first p50 -2.0000, LOD faster in 15/15"
                      " | full detail first p50 +2.0000, LOD faster in 0/15 (p50 direction reverses by order)", lines)

    def test_order_split_does_not_flag_same_direction_or_zero_median(self):
        packet = self.packet()
        pairs = packet["timingEvidence"]["pairs"]
        for index, pair in enumerate(pairs):
            if index % 2 == 0:
                pair["lod"]["serialWallMs"] += 1
        validate_packet(packet, "a" * 40)
        lines = paired_timing_report(pairs)
        self.assertIn("    gpuMs by execution order: LOD first p50 -2.0000, LOD faster in 14/15"
                      " | full detail first p50 -2.0000, LOD faster in 14/15", lines)
        self.assertIn("    serialWallMs by execution order: LOD first p50 +1.0000, LOD faster in 0/15"
                      " | full detail first p50 +0.0000, LOD faster in 0/15", lines)
        self.assertFalse(any("direction reverses" in line for line in lines))

    def test_rejects_missing_duplicate_or_reordered_timing_pairs(self):
        for corruption in (
            lambda pairs: pairs.pop(),
            lambda pairs: pairs.__setitem__(1, pairs[0]),
            lambda pairs: pairs[1].__setitem__("firstPath", "lod"),
        ):
            with self.subTest(corruption=corruption):
                packet = self.packet()
                corruption(packet["timingEvidence"]["pairs"])
                with self.assertRaisesRegex(EvidenceError, "timing pair"):
                    validate_packet(packet, "a" * 40)

    def test_rejects_nonfinite_and_nonnumeric_timing_samples(self):
        for bad in (0, -1, float("nan"), float("inf"), True, "2.0"):
            with self.subTest(bad=bad):
                packet = self.packet()
                packet["timingEvidence"]["pairs"][0]["lod"]["gpuMs"] = bad
                with self.assertRaisesRegex(EvidenceError, "invalid timing sample"):
                    validate_packet(packet, "a" * 40)

    def test_rejects_renderer_mismatch_negative_control(self):
        packet = self.packet()
        packet["rendererObservedTechniqueID"] = FULL_ID
        with self.assertRaisesRegex(EvidenceError, "renderer submissions"):
            validate_packet(packet, "a" * 40)

    def test_rejects_unqualified_or_wrong_revision_packet(self):
        packet = self.packet()
        packet["qualification"] = "experimental"
        with self.assertRaisesRegex(EvidenceError, "not qualified"):
            validate_packet(packet, "a" * 40)
        packet = self.packet()
        with self.assertRaisesRegex(EvidenceError, "revision"):
            validate_packet(packet, "d" * 40)

    def test_rejects_residency_budget_fallback_failure(self):
        packet = self.packet()
        packet["residencyEvidence"]["overBudgetFallbackTechniqueID"] = LOD_ID
        with self.assertRaisesRegex(EvidenceError, "did not fall back"):
            validate_packet(packet, "a" * 40)

    def test_rejects_claimed_fallback_without_renderer_execution(self):
        packet = self.packet()
        packet["residencyEvidence"]["fallbackRendererObservedTechniqueID"] = None
        with self.assertRaisesRegex(EvidenceError, "was not observed"):
            validate_packet(packet, "a" * 40)

    def test_rejects_incomplete_or_uncompleted_repeated_frame_trace(self):
        packet = self.packet()
        packet["repeatedFrameEvidence"]["frames"].pop()
        with self.assertRaisesRegex(EvidenceError, "trace is incomplete"):
            validate_packet(packet, "a" * 40)
        packet = self.packet()
        packet["repeatedFrameEvidence"]["frames"][1]["completionStatus"] = "error"
        with self.assertRaisesRegex(EvidenceError, "did not complete"):
            validate_packet(packet, "a" * 40)

    def test_rejects_wrong_repeated_frame_readback_or_target_reuse(self):
        packet = self.packet()
        packet["repeatedFrameEvidence"]["frames"][0]["readbackSHA256"] = "d" * 64
        with self.assertRaisesRegex(EvidenceError, "differs from the selected"):
            validate_packet(packet, "a" * 40)
        packet = self.packet()
        packet["repeatedFrameEvidence"]["targetResourceEvidence"]["sameTargetPoolReusedAcrossFrames"] = False
        with self.assertRaisesRegex(EvidenceError, "did not reuse"):
            validate_packet(packet, "a" * 40)

    def saved_run(self, revision):
        packets = [self.packet() for _ in INSTANCE_TIERS]
        for tier, packet in zip(INSTANCE_TIERS, packets):
            packet["engineRevision"] = revision
            packet["instanceCount"] = tier
        return packets

    def write_compare_logs(self, directory, baseline, candidate):
        paths = [Path(directory, name) for name in ("baseline.log", "candidate.log")]
        for file, packets, prefix in zip(paths, (baseline, candidate), ("", "2026-12-11T17:23:45.123Z ")):
            file.write_bytes("\r\n".join(prefix + PREFIX + json.dumps(packet) for packet in packets).encode("utf-8"))
        return paths

    def compare_paths(self, paths, *options):
        return subprocess.run([sys.executable, __file__, "--compare", *map(str, paths), *options],
                              capture_output=True, text=True, check=False)

    def compare(self, baseline, candidate):
        with tempfile.TemporaryDirectory() as directory:
            return self.compare_paths(self.write_compare_logs(directory, baseline, candidate))

    def test_compares_matching_saved_runs_and_preserves_measured_zero(self):
        baseline = self.saved_run("a" * 40)
        candidate = self.saved_run("d" * 40)
        for pair in candidate[0]["timingEvidence"]["pairs"]:
            pair["fullDetail"]["cpuEncodeMs"] = 0.0
        result = self.compare(baseline, candidate)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("fullDetail cpuEncodeMs: p50 2.0000 → 0.0000, p95 2.0000 → 0.0000", result.stdout)
        self.assertIn(f"Baseline {'a' * 40} → candidate {'d' * 40}", result.stdout)

    def test_refuses_incompatible_or_incomplete_runs_without_timing_output(self):
        baseline = self.saved_run("a" * 40)
        controls = (
            ("fixture digest", lambda p: p.__setitem__("fixtureSHA256", "d" * 64)),
            ("resolution", lambda p: p["resolution"].__setitem__("width", 1920)),
            ("ordered LOD tier", lambda p: p.__setitem__("instanceCount", 1024)),
            ("warmup count", lambda p: p["timingEvidence"].__setitem__("warmupPairCount", 4)),
            ("timing pair trace", lambda p: p["timingEvidence"]["pairs"].pop()),
            ("execution order", lambda p: p["timingEvidence"]["pairs"][0].__setitem__("firstPath", "fullDetail")),
            ("timing protocol", lambda p: p["timingEvidence"].__setitem__("protocolID", "other-v1")),
            ("runner class", lambda p: p["timingEvidence"].__setitem__("runnerClass", "physical:lab")),
            ("runner class recorded at capture", lambda p: p["timingEvidence"].pop("runnerClass")),
            ("Metal device", lambda p: p.__setitem__("hardwareScopeID", "Other Metal device")),
            ("operating system", lambda p: p["timingEvidence"].__setitem__("operatingSystem", "Other OS")),
            ("build configuration", lambda p: p["timingEvidence"].__setitem__("buildConfiguration", "debug")),
            ("missing timing measurement", lambda p: p["timingEvidence"]["pairs"][0]["lod"].pop("cpuEncodeMs")),
            ("missing timing measurement", lambda p: p["timingEvidence"]["pairs"][0]["lod"].__setitem__("cpuEncodeMs", None)),
        )
        for message, corrupt in controls:
            with self.subTest(message=message):
                candidate = self.saved_run("d" * 40)
                for packet in candidate:
                    corrupt(packet)
                result = self.compare(baseline, candidate)
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertIn(message, result.stderr)
                self.assertEqual(result.stdout, "")

    def test_receipt_binds_exact_log_bytes_and_reports_signed_percentiles(self):
        baseline = self.saved_run("a" * 40)
        candidate = self.saved_run("d" * 40)
        for index, pair in enumerate(candidate[0]["timingEvidence"]["pairs"]):
            pair["fullDetail"]["gpuMs"] += -1 if index < 28 else 2
            pair["fullDetail"]["cpuEncodeMs"] = 0
        with tempfile.TemporaryDirectory() as directory:
            paths = self.write_compare_logs(directory, baseline, candidate)
            receipt_path = Path(directory, "receipt.json")
            plain = self.compare_paths(paths)
            self.assertFalse(receipt_path.exists())
            result = self.compare_paths(paths, "--receipt-json", str(receipt_path))
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout, plain.stdout)
            receipt = json.loads(receipt_path.read_bytes())
            self.assertEqual(receipt["kind"], "aegis-lod-comparison")
            self.assertEqual(receipt["schemaVersion"], 1)
            self.assertEqual(receipt["compatibility"], {"verdict": "comparable"})
            self.assertEqual(receipt["unit"], "milliseconds")
            self.assertEqual(receipt["deltaConvention"], "candidate_minus_baseline")
            self.assertEqual(receipt["percentileMethod"], "nearest_rank")
            for role, path, revision in zip(("baseline", "candidate"), paths, ("a" * 40, "d" * 40)):
                self.assertEqual(receipt[role], {"engineRevision": revision,
                                                "captureSHA256": hashlib.sha256(path.read_bytes()).hexdigest()})
            self.assertEqual([tier["instanceCount"] for tier in receipt["tiers"]], [256, 1024, 4096])
            self.assertTrue(all(len(tier["measurements"]) == 6 for tier in receipt["tiers"]))
            rows = {(row["path"], row["metric"]): row for row in receipt["tiers"][0]["measurements"]}
            gpu = rows[("fullDetail", "gpuMs")]
            self.assertEqual(gpu["p50"], {"baseline": 18, "candidate": 17, "delta": -1})
            self.assertEqual(gpu["p95"], {"baseline": 32, "candidate": 34, "delta": 2})
            self.assertEqual(rows[("fullDetail", "cpuEncodeMs")]["p50"]["candidate"], 0)

    def test_incompatible_receipt_omits_measurements_and_invalid_input_omits_receipt(self):
        baseline = self.saved_run("a" * 40)
        candidate = self.saved_run("d" * 40)
        candidate[0]["fixtureSHA256"] = "d" * 64
        with tempfile.TemporaryDirectory() as directory:
            paths = self.write_compare_logs(directory, baseline, candidate)
            receipt_path = Path(directory, "receipt.json")
            result = self.compare_paths(paths, "--receipt-json", str(receipt_path))
            self.assertEqual(result.returncode, 2, result.stderr)
            self.assertEqual(result.stdout, "")
            receipt = json.loads(receipt_path.read_bytes())
            self.assertEqual(receipt["compatibility"], {"verdict": "incompatible",
                                                        "reason": "fixture digest differs at the 256-instance tier"})
            self.assertNotIn("tiers", receipt)
            self.assertEqual(receipt["candidate"]["captureSHA256"], hashlib.sha256(paths[1].read_bytes()).hexdigest())

            paths[1].write_bytes(b"truncated capture\n")
            invalid_path = Path(directory, "invalid.json")
            result = self.compare_paths(paths, "--receipt-json", str(invalid_path))
            self.assertEqual(result.returncode, 2, result.stderr)
            self.assertEqual(result.stdout, "")
            self.assertFalse(invalid_path.exists())

    def test_receipt_cannot_overwrite_an_input(self):
        with tempfile.TemporaryDirectory() as directory:
            paths = self.write_compare_logs(directory, self.saved_run("a" * 40), self.saved_run("d" * 40))
            original = paths[0].read_bytes()
            result = self.compare_paths(paths, "--receipt-json", str(paths[0]))
            self.assertEqual(result.returncode, 2, result.stderr)
            self.assertEqual(result.stdout, "")
            self.assertEqual(paths[0].read_bytes(), original)

    def test_distinct_timings_accepts_changed_samples_at_all_tiers(self):
        baseline = self.saved_run("a" * 40)
        candidate = self.saved_run("d" * 40)
        for packet in candidate:
            packet["timingEvidence"]["pairs"][0]["lod"]["gpuMs"] += 0.5
        with tempfile.TemporaryDirectory() as directory:
            paths = self.write_compare_logs(directory, baseline, candidate)
            receipt_path = Path(directory, "receipt.json")
            strict = self.compare_paths(paths, "--receipt-json", str(receipt_path), "--require-distinct-timings")
            self.assertEqual(strict.returncode, 0, strict.stderr)
            self.assertEqual(strict.stdout, self.compare_paths(paths).stdout)
            receipt = json.loads(receipt_path.read_bytes())
            self.assertEqual(receipt["distinctTimingCheck"], {"verdict": "passed", "identicalInstanceTiers": []})

    def test_distinct_timings_rejects_repackaged_replay_without_changing_default(self):
        baseline = self.saved_run("a" * 40)
        candidate = self.saved_run("d" * 40)
        for packet in candidate:
            pairs = packet["timingEvidence"]["pairs"]
            for pair, source in zip(pairs, reversed(copy.deepcopy(pairs))):
                for path in TIMING_PATHS:
                    pair[path] = source[path]
                pair["fullDetail"]["cpuEncodeMs"] = 2  # Numerically equal to the baseline's 2.0.
                pair["captureNote"] = "repackaged"
        with tempfile.TemporaryDirectory() as directory:
            paths = self.write_compare_logs(directory, baseline, candidate)
            receipt_path = Path(directory, "receipt.json")
            ordinary = self.compare_paths([paths[0], paths[0]])
            self.assertEqual(ordinary.returncode, 0, ordinary.stderr)
            self.assertIn("Offscreen timings", ordinary.stdout)
            strict = self.compare_paths(paths, "--require-distinct-timings", "--receipt-json", str(receipt_path))
            self.assertEqual(strict.returncode, 2, strict.stderr)
            self.assertEqual(strict.stdout, "")
            self.assertIn("identical measured timing samples at instance tiers 256, 1024, 4096", strict.stderr)
            receipt = json.loads(receipt_path.read_bytes())
            self.assertEqual(receipt["compatibility"], {"verdict": "comparable"})
            self.assertEqual(receipt["distinctTimingCheck"], {"verdict": "rejected",
                                                             "identicalInstanceTiers": [256, 1024, 4096]})
            self.assertNotEqual(receipt["baseline"]["captureSHA256"], receipt["candidate"]["captureSHA256"])
            self.assertNotIn("tiers", receipt)

    def test_distinct_timings_rejects_one_identical_tier(self):
        baseline = self.saved_run("a" * 40)
        candidate = self.saved_run("d" * 40)
        for packet in (candidate[0], candidate[2]):
            packet["timingEvidence"]["pairs"][0]["lod"]["gpuMs"] += 0.5
        with tempfile.TemporaryDirectory() as directory:
            paths = self.write_compare_logs(directory, baseline, candidate)
            strict = self.compare_paths(paths, "--require-distinct-timings")
            self.assertEqual(strict.returncode, 2, strict.stderr)
            self.assertEqual(strict.stdout, "")
            self.assertTrue(strict.stderr.rstrip().endswith("identical measured timing samples at instance tiers 1024"))


def run_benchmark(executable: Path, revision: str) -> str:
    if not REVISION.fullmatch(revision):
        raise SystemExit("engine revision must be a 40-character lowercase SHA")
    completed = subprocess.run(
        [str(executable), "--scene-snapshot-lod-report", "--engine-revision", revision],
        capture_output=True, text=True, check=False,
    )
    if completed.stdout:
        print(completed.stdout, end="")
    if completed.stderr:
        print(completed.stderr, end="", file=sys.stderr)
    if completed.returncode != 0:
        raise SystemExit(completed.returncode)
    packets = validated_run(completed.stdout, revision)
    if (runner := os.environ.get("AEGIS_BENCHMARK_RUNNER_CLASS")) is not None:
        if comparison_context(packets)["runner class"] != runner:
            raise EvidenceError("capture runner class differs from the supplied environment")
    for packet in packets:
        negative_cases = [
            ("mismatched renderer", lambda candidate: candidate.__setitem__("rendererObservedTechniqueID", FULL_ID)),
            ("missing repeated frame", lambda candidate: candidate["repeatedFrameEvidence"]["frames"].pop()),
            ("incomplete repeated frame", lambda candidate: candidate["repeatedFrameEvidence"]["frames"][0].__setitem__("completionStatus", "failed")),
            ("mismatched repeated readback", lambda candidate: candidate["repeatedFrameEvidence"]["frames"][0].__setitem__("readbackSHA256", "d" * 64)),
            ("unreused target pool", lambda candidate: candidate["repeatedFrameEvidence"]["targetResourceEvidence"].__setitem__("sameTargetPoolReusedAcrossFrames", False)),
            ("missing timing pair", lambda candidate: candidate["timingEvidence"]["pairs"].pop()),
        ]
        for label, corrupt in negative_cases:
            negative = copy.deepcopy(packet)
            corrupt(negative)
            try:
                validate_packet(negative, revision)
            except EvidenceError:
                pass
            else:
                raise SystemExit(f"{label} fixture unexpectedly passed evidence validation")
        print(f"Validated technique evidence SHA-256: {canonical_sha256(packet)}")
        print(f"{packet['instanceCount']} instances, paired LOD minus full-detail milliseconds:")
        pairs = packet["timingEvidence"]["pairs"]
        for line in paired_timing_report(pairs):
            print(line)
    return completed.stdout


def verify_two_captures(executable: Path, revision: str) -> None:
    if not RUNNER_CLASS.fullmatch(os.environ.get("AEGIS_BENCHMARK_RUNNER_CLASS", "")):
        raise EvidenceError("set AEGIS_BENCHMARK_RUNNER_CLASS before capturing the two runs")

    with tempfile.TemporaryDirectory(prefix="aegis-lod-repeat-") as directory:
        baseline, candidate, mismatched = [Path(directory, name) for name in
                                           ("baseline.log", "candidate.log", "mismatched.log")]
        timing_digests = []
        for index, log in enumerate((baseline, candidate), start=1):
            print(f"Begin LOD capture {index}/2", flush=True)
            log.write_text(run_benchmark(executable, revision), encoding="utf-8")
            packets, _ = read_saved_run(log)
            digest = canonical_sha256({"timingPairsByTier": [p["timingEvidence"]["pairs"] for p in packets]})
            timing_digests.append(digest)
            print(f"LOD capture {index}/2 timing SHA-256: {digest}")
            print(f"End LOD capture {index}/2", flush=True)
        if timing_digests[0] == timing_digests[1]:
            raise EvidenceError("capture timing samples are identical")

        cli = [sys.executable, __file__, "--compare", str(baseline)]
        subprocess.run([*cli, str(candidate)], check=True)
        print("Independent LOD capture comparison accepted")

        packets, _ = read_saved_run(candidate)
        original = packets[0]["fixtureSHA256"]
        packets[0]["fixtureSHA256"] = ("1" if original[0] == "0" else "0") + original[1:]
        mismatched.write_text("".join(PREFIX + json.dumps(packet) + "\n" for packet in packets), encoding="utf-8")
        rejected = subprocess.run([*cli, str(mismatched)], capture_output=True, text=True, check=False)
        if (rejected.returncode != 2 or rejected.stdout
                or "fixture digest differs at the 256-instance tier" not in rejected.stderr):
            raise EvidenceError("comparison failed to reject the mismatched fixture without timing output")
        print(f"LOD mismatched capture rejected with no timing output: {rejected.stderr.strip()}")


if __name__ == "__main__":
    if len(sys.argv) == 2 and sys.argv[1] == "--self-test":
        suite = unittest.defaultTestLoader.loadTestsFromTestCase(EvidenceValidationTests)
        result = unittest.TextTestRunner(verbosity=2).run(suite)
        raise SystemExit(0 if result.wasSuccessful() else 1)
    if sys.argv[1:2] == ["--compare"]:
        parser = argparse.ArgumentParser(prog=f"{Path(sys.argv[0]).name} --compare", allow_abbrev=False)
        parser.add_argument("baseline_log", type=Path)
        parser.add_argument("candidate_log", type=Path)
        parser.add_argument("--receipt-json", type=Path, metavar="FILE")
        parser.add_argument("--require-distinct-timings", action="store_true",
                            help="reject a matching set of measured pairs at any instance tier")
        options = parser.parse_args(sys.argv[2:])
        try:
            raise SystemExit(compare_saved_runs(options.baseline_log, options.candidate_log, options.receipt_json,
                                                require_distinct_timings=options.require_distinct_timings))
        except (OSError, ValueError) as error:
            print(f"Cannot compare: {error}", file=sys.stderr)
            raise SystemExit(2) from None
    if len(sys.argv) == 4 and sys.argv[1] == "--verify-two-captures":
        try:
            verify_two_captures(Path(sys.argv[2]), sys.argv[3])
        except (OSError, ValueError, subprocess.CalledProcessError) as error:
            raise SystemExit(str(error)) from None
        raise SystemExit(0)
    if len(sys.argv) != 3:
        raise SystemExit(f"Usage: {Path(sys.argv[0]).name} AEGIS_BENCHMARK ENGINE_REVISION"
                         " | --compare BASELINE_LOG CANDIDATE_LOG [--receipt-json FILE] [--require-distinct-timings]"
                         " | --verify-two-captures AEGIS_BENCHMARK ENGINE_REVISION | --self-test")
    run_benchmark(Path(sys.argv[1]), sys.argv[2])
