#!/usr/bin/env python3
"""Run the synthetic LOD technique-selection benchmark and validate its evidence packet."""

from __future__ import annotations

import copy
import hashlib
import json
import math
import re
import subprocess
import sys
import unittest
from pathlib import Path

PREFIX = "Technique evidence: "
FIXTURE_ID = "scene-snapshot-lod-synthetic-v1"
WORKLOAD_ID = "scene.snapshot.lod.synthetic.v1"
LOD_ID = "scene.snapshot.lod.screen-space"
FULL_ID = "scene.snapshot.full-detail"
SHA256 = re.compile(r"[0-9a-f]{64}")
REVISION = re.compile(r"[0-9a-f]{40}")
INSTANCE_TIERS = (256, 1024, 4096)
TIMING_METRICS = ("cpuEncodeMs", "gpuMs", "serialWallMs")
WARMUP_PAIRS = 5
MEASURED_PAIRS = 30


class EvidenceError(ValueError):
    pass


def validate_packet(packet: dict, expected_revision: str) -> None:
    if packet.get("schemaVersion") != 1:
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
    if not isinstance(resolution, dict) or (resolution.get("width"), resolution.get("height")) != (1280, 720):
        raise EvidenceError("unexpected offscreen resolution")
    evidence = packet.get("rendererEvidence")
    if not isinstance(evidence, dict):
        raise EvidenceError("renderer evidence is missing")
    if not isinstance(evidence.get("readbackSHA256"), str) or not SHA256.fullmatch(evidence["readbackSHA256"]):
        raise EvidenceError("readback digest is missing or malformed")
    if evidence.get("matchesFullDetailReadback") is not True:
        raise EvidenceError("selected output did not match the full-detail reference")
    if evidence.get("redVisiblePixels", 0) <= 100 or evidence.get("greenVisiblePixels", 0) <= 100:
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
    if not isinstance(evidence, dict) or evidence.get("warmupPairCount") != WARMUP_PAIRS:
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
        for path in ("fullDetail", "lod"):
            sample = pair.get(path)
            if not isinstance(sample, dict):
                raise EvidenceError(f"invalid timing sample for pair {index}, {path}")
            for metric in TIMING_METRICS:
                value = sample.get(metric)
                if (type(value) not in (int, float) or not 0 <= value <= sys.float_info.max
                        or (metric != "cpuEncodeMs" and value == 0)):
                    raise EvidenceError(f"invalid timing sample for pair {index}, {path}.{metric}")


def paired_timing_summary(pairs: list) -> dict:
    summary = {}
    for metric in TIMING_METRICS:
        deltas = sorted(pair["lod"][metric] - pair["fullDetail"][metric] for pair in pairs)
        count = len(deltas)
        summary[metric] = (deltas[math.ceil(count * 0.5) - 1],
                           deltas[math.ceil(count * 0.95) - 1],
                           sum(delta < 0 for delta in deltas))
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
                "operatingSystem": "Synthetic OS",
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


def run_benchmark(executable: Path, revision: str) -> int:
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
    packets = []
    for line in completed.stdout.splitlines():
        if line.startswith(PREFIX):
            packets.append(json.loads(line[len(PREFIX):]))
    for packet in packets:
        validate_packet(packet, revision)
    if tuple(packet["instanceCount"] for packet in packets) != INSTANCE_TIERS:
        raise SystemExit(f"expected one evidence packet per ordered LOD tier {INSTANCE_TIERS}")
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
    return 0


if __name__ == "__main__":
    if len(sys.argv) == 2 and sys.argv[1] == "--self-test":
        suite = unittest.defaultTestLoader.loadTestsFromTestCase(EvidenceValidationTests)
        result = unittest.TextTestRunner(verbosity=2).run(suite)
        raise SystemExit(0 if result.wasSuccessful() else 1)
    if len(sys.argv) != 3:
        raise SystemExit(f"Usage: {Path(sys.argv[0]).name} AEGIS_BENCHMARK ENGINE_REVISION | --self-test")
    raise SystemExit(run_benchmark(Path(sys.argv[1]), sys.argv[2]))
