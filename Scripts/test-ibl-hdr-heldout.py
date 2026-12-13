#!/usr/bin/env python3
"""Validate the frozen CPU held-out specular HDR oracle and candidate report."""

from __future__ import annotations

import json
import math
import subprocess
import sys


FIXTURE_HASHES = {
    "heldout-sun-slit": "e7f5c34c073dd8a2ed83eb7a5ec249d1cf6c36bd1893f03c8fadcf8a2dbce8d1",
    "heldout-gallery-panels": "7457c47bab9f2f1f303793fcd01700f596be05b13b7e932ada0f81798b944239",
}
SAMPLE_COUNTS = [32, 64, 128, 256, 512, 1024]
PROPOSALS = {"ndf-mis", "visible-normal-mis"}
N_DOT_V = [0.22, 0.38, 0.58, 0.78, 0.94, 0.47]
AZIMUTH = [-1.15, -0.55, 0.05, 0.55, 1.15, 2.10]
ROUGHNESSES = [0.08, 0.12, 0.20, 0.35]
FIXTURES = ["heldout-sun-slit", "heldout-gallery-panels"]
FROZEN_TOLERANCE = (
    "per channel abs(error) <= max(0.01 linear radiance, 3% of reference); "
    "oracle convergence max(0.005, 1% of finer value)"
)


def dot(left: list[float], right: list[float]) -> float:
    return sum(a * b for a, b in zip(left, right))


def cross(left: list[float], right: list[float]) -> list[float]:
    return [left[1] * right[2] - left[2] * right[1],
            left[2] * right[0] - left[0] * right[2],
            left[0] * right[1] - left[1] * right[0]]


def normalize(vector: list[float]) -> list[float]:
    length = math.sqrt(dot(vector, vector))
    return [component / length for component in vector]


def verify_candidate_outcome(outcome: dict, reference: list[float]) -> bool:
    radiance = outcome.get("radiance")
    if not isinstance(radiance, list) or len(radiance) != 3 or not all(
        isinstance(channel, (int, float)) and math.isfinite(channel) for channel in radiance
    ):
        fail("candidate radiance is invalid")
    absolute_errors = [abs(float(radiance[i]) - float(reference[i])) for i in range(3)]
    relative_errors = [absolute_errors[i] / max(1e-5, abs(float(reference[i]))) for i in range(3)]
    maximum_absolute = max(absolute_errors)
    maximum_relative = max(relative_errors)
    passed = all(absolute_errors[i] <= max(0.01, 0.03 * abs(float(reference[i]))) for i in range(3))
    if outcome.get("passed") is not passed:
        fail("candidate pass flag does not match the frozen per-channel tolerance")
    for key, expected in (("maximumAbsoluteError", maximum_absolute),
                          ("maximumRelativeError", maximum_relative)):
        if not math.isclose(float(outcome.get(key, math.nan)), expected, rel_tol=1e-12, abs_tol=1e-12):
            fail(f"candidate {key} does not match the serialized radiance/reference values")
    return passed


def verify_oracle_agreement(coarse: list[float], fine: list[float]) -> bool:
    return all(
        abs(float(coarse[i]) - float(fine[i])) <= max(0.005, 0.01 * abs(float(fine[i])))
        for i in range(3)
    )


def finite_rgb(value: object) -> bool:
    return isinstance(value, list) and len(value) == 3 and all(
        isinstance(channel, (int, float)) and math.isfinite(channel) for channel in value
    )


def expected_world_view(view_index: int) -> tuple[list[float], list[float]]:
    normal = normalize([0.31, 0.22, 0.925]) if view_index == 5 else [0.0, 0.0, 1.0]
    tangent = normalize(cross([0.0, 1.0, 0.0], normal))
    bitangent = cross(normal, tangent)
    nv = N_DOT_V[view_index]
    angle = AZIMUTH[view_index]
    tangent_magnitude = -math.sqrt(1.0 - nv * nv)
    local = [tangent_magnitude * math.cos(angle), tangent_magnitude * math.sin(angle), nv]
    world = [tangent[i] * local[0] + bitangent[i] * local[1] + normal[i] * local[2]
             for i in range(3)]
    return normal, world


def fail(message: str) -> None:
    raise SystemExit(f"Held-out HDR regression failed: {message}")


def main() -> int:
    experiment = sys.argv[1] if len(sys.argv) == 3 and sys.argv[1] in {
        "--compensated", "--product", "--product-power", "--owen"
    } else None
    if experiment is not None:
        executable = sys.argv[2]
    elif len(sys.argv) == 2:
        executable = sys.argv[1]
    else:
        fail("usage: test-ibl-hdr-heldout.py [--compensated|--product|--product-power|--owen] /path/to/aegis-benchmark")
    proposals = {"visible-normal-mis"} if experiment is not None else PROPOSALS
    if not executable or executable.startswith("--"):
        fail("usage: test-ibl-hdr-heldout.py [--compensated|--product|--product-power|--owen] /path/to/aegis-benchmark")

    try:
        result = subprocess.run(
            [executable, {
                "--compensated": "--ibl-hdr-heldout-compensated-report",
                "--product": "--ibl-hdr-heldout-product-report",
                "--product-power": "--ibl-hdr-heldout-product-power-report",
                "--owen": "--ibl-hdr-heldout-owen-report",
            }.get(experiment, "--ibl-hdr-heldout-report")],
            check=False,
            capture_output=True,
            text=True,
            timeout=90,
        )
    except (OSError, subprocess.TimeoutExpired) as error:
        fail(f"benchmark did not complete: {error}")
    if result.returncode != 0:
        fail(f"benchmark exited {result.returncode}: {result.stderr.strip()}")
    try:
        report = json.loads(result.stdout)
    except json.JSONDecodeError as error:
        fail(f"benchmark did not return JSON: {error}")

    if report.get("schemaVersion") != 1 or report.get("caseCount") != 48:
        fail("expected schema 1 and the frozen 48-case matrix")
    if report.get("fixtures") != FIXTURES or report.get("fixtureDimensions") != [64, 32]:
        fail("held-out fixture names or dimensions changed")
    digests = {item.get("name"): item.get("sha256LittleEndianFloat64RGB")
               for item in report.get("fixtureDigests", [])}
    if digests != FIXTURE_HASHES:
        fail("held-out synthetic HDR inputs changed")
    if report.get("sampleCountsPerProposal") != SAMPLE_COUNTS or report.get("sequenceShiftsPerCase") != 8:
        fail("sample-count or deterministic sequence matrix changed")
    if "bases 2/3" not in report.get("samplingMethod", "") or "Walker alias" not in report.get("samplingMethod", ""):
        fail("candidate proposal or matched sequence scheme is missing")
    if experiment != "--product-power" and "precomputed local directions and environment PDFs" not in report.get("metalProfileMethod", ""):
        fail("Metal profile scope is not disclosed")
    if experiment == "--product-power" and "CPU-only" not in report.get("metalProfileMethod", ""):
        fail("CPU-only candidate scope is not disclosed")
    expected_modes = {
        "--compensated": "MIS-compensated normal-independent HDR luminance PDF",
        "--product": "Per-case luminance times Cook-Torrance GGX target proxy",
        "--product-power": "Per-case luminance times Cook-Torrance GGX target proxy",
        "--owen": "Uncompensated HDR luminance-times-solid-angle PDF",
    }
    if experiment is not None and not report.get("environmentProposalMode", "").startswith(expected_modes[experiment]):
        fail("experimental environment proposal is not identified")
    if experiment == "--compensated" and report.get("uniformControlFallbackStatus") != "passed":
        fail("uniform HDR control did not exercise baseline fallback")
    if experiment != "--compensated" and report.get("uniformControlFallbackStatus") != "not_run":
        fail("baseline control must disclose that the uniform fallback was not run")
    if not math.isfinite(report.get("proposalTablePreparationMilliseconds", math.nan)) or report[
        "proposalTablePreparationMilliseconds"
    ] < 0:
        fail("proposal table preparation timing is invalid")
    if report.get("tolerance") != FROZEN_TOLERANCE:
        fail("the frozen candidate and oracle tolerance changed")
    if not math.isfinite(report.get("aliasPDFConsistencyError", math.nan)) or report["aliasPDFConsistencyError"] > 1e-5:
        fail("environment alias sample/PDF agreement failed")

    measurements = report.get("measurements")
    if not isinstance(measurements, list) or len(measurements) != 48:
        fail("held-out measurements are incomplete")
    seen_cases: set[tuple[str, str, float]] = set()
    verified_passes: dict[tuple[str, int], list[list[bool]]] = {
        (proposal, count): [] for proposal in proposals for count in SAMPLE_COUNTS
    }
    verified_first_outcomes: dict[tuple[str, int], list[dict]] = {
        (proposal, count): [] for proposal in proposals for count in SAMPLE_COUNTS
    }
    for measurement in measurements:
        reference = measurement.get("reference")
        coarse = measurement.get("coarseOracle")
        fine = measurement.get("fineOracle")
        if not finite_rgb(reference) or not finite_rgb(coarse) or not finite_rgb(fine):
            fail("invalid independent reference radiance")
        coarse_agreement = verify_oracle_agreement(coarse, fine)
        fine_agreement = verify_oracle_agreement(fine, reference)
        if measurement.get("coarseFineAgreement") is not coarse_agreement:
            fail("coarse/fine oracle convergence flag does not match the serialized radiance values")
        if measurement.get("fineReferenceAgreement") is not fine_agreement:
            fail("fine/reference oracle convergence flag does not match the serialized radiance values")
        if measurement.get("referenceConverged") is not fine_agreement:
            fail("reference convergence flag does not match the final two serialized oracle tiers")
        if not fine_agreement:
            fail("the final two independent hemisphere oracle tiers did not converge")
        if measurement.get("referenceSamples") != 8_388_608:
            fail("the frozen final hemisphere oracle tier changed")
        if set(measurement.get("candidates", {})) != proposals:
            fail("expected matched NDF-MIS and visible-normal MIS candidates")
        view_index = int(measurement.get("view", "").removeprefix("heldout-view-"))
        if not 0 <= view_index < len(N_DOT_V):
            fail("held-out view identifier changed")
        expected_normal, expected_view = expected_world_view(view_index)
        for key, expected in (("normal", expected_normal), ("viewDirection", expected_view)):
            actual = measurement.get(key)
            if not isinstance(actual, list) or len(actual) != 3 or any(
                not math.isclose(float(actual[i]), expected[i], rel_tol=0, abs_tol=1e-8) for i in range(3)
            ):
                fail(f"frozen {key} changed for {measurement.get('view')}")
        if not math.isclose(measurement.get("nDotV", math.nan), N_DOT_V[view_index], rel_tol=0, abs_tol=1e-8):
            fail("frozen N dot V grid changed")
        if measurement.get("metallic") != 1.0 or measurement.get("roughness") not in ROUGHNESSES:
            fail("frozen metallic/roughness grid changed")
        identity = (measurement.get("fixture", ""), measurement.get("view", ""), measurement.get("roughness"))
        if identity in seen_cases:
            fail("held-out map/view/roughness case was duplicated")
        seen_cases.add(identity)
        for proposal in proposals:
            candidate_counts = measurement["candidates"][proposal]
            if [item.get("samplesPerProposal") for item in candidate_counts] != SAMPLE_COUNTS:
                fail("per-case candidate sample grid changed")
            for item in candidate_counts:
                sequence_outcomes = item.get("sequenceOutcomes")
                if item.get("sequenceCount") != 8 or not isinstance(sequence_outcomes, list) or len(sequence_outcomes) != 8:
                    fail("per-case sequence-shift coverage changed")
                sequence_passes = [verify_candidate_outcome(outcome, reference) for outcome in sequence_outcomes]
                if item.get("firstSequence") != sequence_outcomes[0]:
                    fail("first-sequence summary diverged from its full shifted-sequence results")
                if item.get("passingSequences") != sum(sequence_passes):
                    fail("passing sequence count does not match the frozen tolerance")
                key = (proposal, item["samplesPerProposal"])
                verified_passes[key].append(sequence_passes)
                verified_first_outcomes[key].append(sequence_outcomes[0])
    if seen_cases != {
        (fixture, f"heldout-view-{view_index}", roughness)
        for fixture in FIXTURES for view_index in range(len(N_DOT_V)) for roughness in ROUGHNESSES
    }:
        fail("held-out map/view/material Cartesian matrix is incomplete")

    summaries = report.get("summaries")
    if not isinstance(summaries, list) or len(summaries) != len(proposals) * len(SAMPLE_COUNTS):
        fail("candidate summary coverage is incomplete")
    by_key = {(item.get("proposal"), item.get("samplesPerProposal")): item for item in summaries}
    if len(by_key) != len(summaries) or set(by_key) != {
        (proposal, count) for proposal in proposals for count in SAMPLE_COUNTS
    }:
        fail("candidate summary matrix changed")
    if any(item.get("cases") != 48 for item in summaries):
        fail("candidate count is missing held-out cases")

    for key, summary in by_key.items():
        case_passes = verified_passes[key]
        first_outcomes = verified_first_outcomes[key]
        expected_variant_misses = sum(8 - sum(passes) for passes in case_passes)
        expected_first_misses = sum(not outcome["passed"] for outcome in first_outcomes)
        absolute_errors = [outcome["maximumAbsoluteError"] for outcome in first_outcomes]
        relative_errors = [outcome["maximumRelativeError"] for outcome in first_outcomes]
        expected_metrics = {
            "sequenceVariantMisses": expected_variant_misses,
            "firstSequenceMisses": expected_first_misses,
            "firstSequenceMeanMaximumAbsoluteError": sum(absolute_errors) / len(absolute_errors),
            "firstSequenceMaximumAbsoluteError": max(absolute_errors),
            "firstSequenceMaximumRelativeError": max(relative_errors),
        }
        for metric, expected in expected_metrics.items():
            actual = summary.get(metric)
            if isinstance(expected, int):
                if actual != expected:
                    fail(f"candidate summary {metric} does not match independently verified samples")
            elif not math.isclose(float(actual), expected, rel_tol=1e-12, abs_tol=1e-12):
                fail(f"candidate summary {metric} does not match independently verified samples")

    vndf_512 = sum(8 - sum(passes) for passes in verified_passes[("visible-normal-mis", 512)])
    vndf_1024 = sum(8 - sum(passes) for passes in verified_passes[("visible-normal-mis", 1024)])
    if experiment is not None:
        candidate_name = (
            "MIS-compensated environment proposal" if experiment == "--compensated"
            else "Power-heuristic product-proxy proposal" if experiment == "--product-power"
            else "Owen-scrambled sequence" if experiment == "--owen"
            else "Product-proxy environment proposal"
        )
        qualification = (
            f"{candidate_name} meets the numerical gate at 1,024/proposal."
            if vndf_1024 == 0 else f"{candidate_name} does not meet the numerical gate at 1,024/proposal."
        )
    else:
        ndf_512 = sum(8 - sum(passes) for passes in verified_passes[("ndf-mis", 512)])
        ndf_1024 = sum(8 - sum(passes) for passes in verified_passes[("ndf-mis", 1024)])
        qualifies_at_1024 = ndf_1024 == 0 or vndf_1024 == 0
        qualification = "A candidate meets the numerical gate at 1,024/proposal." if qualifies_at_1024 else "No candidate meets the numerical gate at 1,024/proposal."

    metal = report.get("metalProfile")
    if not isinstance(metal, dict) or metal.get("status") not in {"completed", "unavailable"}:
        fail("Metal profiling status is missing")
    if metal["status"] == "completed":
        profiles = metal.get("profiles")
        expected_profile_count = len(FIXTURES) * len(proposals) * 2
        if not isinstance(profiles, list) or len(profiles) != expected_profile_count or not metal.get("deviceName"):
            fail("the physical Metal profile matrix is incomplete")
        profile_keys = {(item.get("fixture"), item.get("proposal"), item.get("samplesPerProposal"))
                        for item in profiles}
        if profile_keys != {
            (fixture, proposal, count)
            for fixture in FIXTURES for proposal in proposals for count in (64, 512)
        }:
            fail("Metal profiles do not cover both fixtures, proposals and fixed sample counts")
        for profile in profiles:
            if (profile.get("outputWidth"), profile.get("outputHeight")) != (320, 180):
                fail("Metal profile workload changed")
            if profile.get("samplesPerProposal") not in {64, 512}:
                fail("Metal profile sample count changed")
            if profile.get("timingSamples") != 7:
                fail("Metal timing repeat count changed")
            if not math.isfinite(profile.get("medianGPUTimeMilliseconds", math.nan)) or profile["medianGPUTimeMilliseconds"] <= 0:
                fail("invalid Metal GPU timing")
            if not 0 <= profile.get("maximumAbsoluteOutputError", math.inf) <= 0.01:
                fail("Metal output diverged from the CPU candidate")
            if not 0 <= profile.get("maximumRelativeOutputError", math.inf) <= 0.03:
                fail("Metal relative output diverged from the CPU candidate")
        for profile in profiles:
            print(f"{metal['deviceName']} {profile['fixture']} {profile['proposal']} "
                  f"{profile['samplesPerProposal']}/proposal median GPU "
                  f"{profile['medianGPUTimeMilliseconds']:.4f} ms, max absolute/relative CPU delta "
                  f"{profile['maximumAbsoluteOutputError']:.6g}/{profile['maximumRelativeOutputError']:.6g}")
    elif not metal.get("unavailableReason") or metal.get("profiles") != []:
        fail("unavailable Metal profile must state why it was skipped")

    if experiment is not None:
        name = (
            "MIS-compensated" if experiment == "--compensated"
            else "power-heuristic product-proxy" if experiment == "--product-power"
            else "Owen-scrambled"
            if experiment == "--owen"
            else "product-proxy"
        )
        fallback = report["uniformControlFallbackStatus"]
        candidate_label = (
            "Owen-scrambled visible-normal" if experiment == "--owen"
            else f"{name} visible-normal shifted"
        )
        print(
            "Held-out HDR oracle passed: 48 frozen cases and converged references; "
            f"{candidate_label} misses: {vndf_512}/384 at 512 and "
            f"{vndf_1024}/384 at 1,024 samples/proposal. "
            f"Proposal table preparation: {report['proposalTablePreparationMilliseconds']:.3f} ms; "
            f"uniform control fallback: {fallback}. "
            f"Metal profile: {metal['status']}. {qualification}"
        )
    else:
        print(
            "Held-out HDR oracle passed: 48 frozen cases and converged references; "
            f"shifted misses at 512/proposal: NDF {ndf_512}/384, visible-normal {vndf_512}/384; "
            f"at 1,024/proposal: NDF {ndf_1024}/384, visible-normal {vndf_1024}/384. "
            f"Metal profile: {metal['status']}. {qualification}"
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
