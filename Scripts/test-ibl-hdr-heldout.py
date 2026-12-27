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
        type(channel) in (int, float) and math.isfinite(channel) for channel in radiance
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
        type(channel) in (int, float) and math.isfinite(channel) for channel in value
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


TENT_FLAGS = {
    "--tent": "--ibl-hdr-heldout-tent-report",
    "--tent-moving": "--ibl-hdr-moving-tent-report",
    "--tent-seam": "--ibl-hdr-seam-tent-report",
}


def fixture_matrix(mode):
    """Reconstruct the camera directions independently in world space."""
    if mode == "--tent-seam":
        maps = {
            "copper-arcade": "bca6e70fe058e985234bad3f6f098e1d10163420c87da91e5254504862e31809",
            "glass-canopy": "00f6a8d070c5e4949773e5cb0da73d34cc7393040705e51e3946e4de19a6ef58",
        }
        directions = [
            (179.35, 40.3125, -1, 30), (75.9375, 15.3125, -1, 55),
            (-92.8125, 44.0625, 1, 41.25), (-42.1875, 7.6875, -1, 68.25),
            (118.125, 0, -1, 36.5625), (151.875, 76.875, 1, 22.5),
        ]
        poses = {}
        for index, (azimuth, elevation, sign, incidence) in enumerate(directions):
            a, e, i = map(math.radians, (azimuth, elevation, incidence))
            n = [math.sin(e) * math.cos(a), math.cos(e), math.sin(e) * math.sin(a)]
            t = [math.cos(e) * math.cos(a), -math.sin(e), math.cos(e) * math.sin(a)]
            v = [math.cos(i) * x + sign * math.sin(i) * y for x, y in zip(n, t)]
            poses[f"seam-view-{index}"] = (n, v, math.cos(i))
        return maps, poses
    if mode == "--tent-moving":
        maps = {
            "city-dusk": "3407740b820d94f82aa3226965f6eeeb1784a7139ce20e5ff771a0bc5b36a879",
            "gallery-panels": "82916ab5907fee47e11c654c7397c2482ee36792445f5ffd2391ec65760eb88b",
        }
        angles = [-0.95, -0.57, -0.19, 0.19, 0.57, 0.95, 0.0, 1.1]
        cosines = [0.46, 0.58, 0.72, 0.84, 0.67, 0.51, 0.34, 0.52]
        normals = [[0, 0, 1]] * 6 + [normalize([0.31, 0.22, 0.925]), normalize([-0.24, 0.43, 0.87])]
        poses = {}
        for index, (angle, nv, n) in enumerate(zip(angles, cosines, normals)):
            t = normalize(cross([0, 1, 0], n))
            b = cross(n, t)
            scale = math.sqrt(1 - nv * nv) * (1 if index % 2 else -1)
            v = [nv * n[k] + scale * (t[k] * math.cos(angle) + b[k] * math.sin(angle)) for k in range(3)]
            name = f"camera-arc-{index}" if index < 6 else f"rotated-normal-{index - 6}"
            poses[name] = (n, v, nv)
        return maps, poses
    return FIXTURE_HASHES, {
        f"heldout-view-{i}": (*expected_world_view(i), nv) for i, nv in enumerate(N_DOT_V)
    }


def verify_tent_profile(profile, report, poses, roughnesses):
    timings = profile.get("tent")
    if not isinstance(timings, dict):
        fail("missing tent cost evidence")
    count = profile["samplesPerProposal"]
    queries = len(poses) * len(roughnesses)

    def samples(key, expected):
        values = timings.get(key)
        if (not isinstance(values, list) or len(values) != expected
                or not all(type(v) in (int, float) and math.isfinite(v) and v > 0 for v in values)):
            fail(f"tent sample coverage or timing for {key}")
        return values

    gpu = sorted(samples("gpuMS", 7))
    if [gpu[0], gpu[3], gpu[-1]] != [profile[k] for k in (
            "minimumGPUTimeMilliseconds", "medianGPUTimeMilliseconds", "maximumGPUTimeMilliseconds")]:
        fail("GPU durations differ from their summary")
    shifts = 8 if count == 1024 else 0
    sparse = samples("sparseGPUMS", shifts)
    submissions = samples("submissionMS", 7) + samples("sparseSubmissionMS", shifts)
    # Nearest rank p95 within every set of seven or eight requires the maximum.
    if max(submissions) >= 5 or max(gpu + sparse) >= 33.34:
        fail(f"tent GPU or submission budget for {profile['fixture']} at {count}/proposal. "
             f"Dense GPU max {max(gpu):.6f} ms, sparse GPU max {max(sparse, default=0):.6f} ms "
             f"(each must be < 33.34 ms), submit max {max(submissions):.6f} ms (must be < 5 ms)")
    stages = [timings.get("pipelineSetupMS"), timings.get("fixtureUploadMS"),
              report["proposalTablePreparationMilliseconds"], report.get("tentControlMilliseconds"),
              report.get("fixtureGenerationMilliseconds")]
    if any(type(v) not in (int, float) or not math.isfinite(v) or v <= 0 for v in stages):
        fail("invalid setup time")
    build = samples("proposalMS", shifts or 1)
    upload = samples("inputUploadMS", shifts or 1)
    cold = sum(stages) + max(a + b for a, b in zip(build, upload))
    if cold >= 500:
        fail("tent preparation budget")
    allocated = timings.get("largestDispatchAllocation")
    # Allow one dense and one sparse input, CPU copies of both and both
    # fixtures, all per-view tables and a conservative 1 MiB for conversion.
    inputs = queries * count * 32
    minimum = 320 * 180 * 16 + queries * 80 + 64 * 32 * 8 + inputs
    if type(allocated) is not int or allocated < minimum:
        fail("tent dispatch allocation")
    workspace = 2 * allocated + 2 * inputs + report["tentTableBytes"] + 1024**2
    if workspace > 32 * 1024**2:
        fail("tent workspace budget")
    matrix = timings.get("shiftedValues")
    if not isinstance(matrix, list) or len(matrix) != shifts:
        fail("missing sparse GPU shifts")
    seen_frames = set()
    rows = {(row["view"], row["roughness"]): row for row in report["measurements"]
            if row["fixture"] == profile["fixture"]}
    for shift, values in enumerate(matrix):
        if not isinstance(values, list) or len(values) != queries or not all(finite_rgb(v) for v in values):
            fail("incomplete or invalid sparse GPU queries")
        frame = tuple(map(tuple, values))
        if frame in seen_frames:
            fail("duplicate sparse GPU shift across all queries")
        seen_frames.add(frame)
        for index, rgb in enumerate(values):
            view, material = divmod(index, len(roughnesses))
            case = rows[(list(poses)[view], roughnesses[material])]
            cpu = case["candidates"]["visible-normal-mis"][-1]["sequenceOutcomes"][shift]["radiance"]
            for v, truth, estimate in zip(rgb, case["reference"], cpu):
                delta = abs(v - estimate)
                if delta > 0.01 or delta > 0.03 * max(1e-5, abs(estimate)):
                    fail("sparse GPU output diverged from the CPU candidate")
                if abs(v - truth) > max(0.01, 0.03 * abs(truth)):
                    fail("sparse GPU output missed the independent oracle")
    if shifts:
        print(f"{profile['fixture']} {queries * shifts} sparse results matched. "
              f"Cold preparation upper estimate {cold:.3f} ms. Slowest GPU command "
              f"{max(gpu):.3f} ms dense, {max(sparse):.3f} ms sparse. "
              f"Max submit {max(submissions):.3f} ms. Largest dispatch {allocated} bytes. "
              f"Workspace allowance {workspace} bytes.")


def main() -> int:
    experiment = sys.argv[1] if len(sys.argv) == 3 and sys.argv[1] in {
        "--compensated", "--product", "--product-power", "--owen", *TENT_FLAGS
    } else None
    if experiment is not None:
        executable = sys.argv[2]
    elif len(sys.argv) == 2:
        executable = sys.argv[1]
    else:
        fail("usage: test-ibl-hdr-heldout.py [--compensated|--product|--product-power|--owen|--tent|--tent-moving|--tent-seam] /path/to/aegis-benchmark")
    if not executable or executable.startswith("--"):
        fail("usage: test-ibl-hdr-heldout.py [--compensated|--product|--product-power|--owen|--tent|--tent-moving|--tent-seam] /path/to/aegis-benchmark")

    try:
        result = subprocess.run(
            [executable, {
                "--compensated": "--ibl-hdr-heldout-compensated-report",
                "--product": "--ibl-hdr-heldout-product-report",
                "--product-power": "--ibl-hdr-heldout-product-power-report",
                "--owen": "--ibl-hdr-heldout-owen-report",
                **TENT_FLAGS,
            }.get(experiment, "--ibl-hdr-heldout-report")],
            check=False,
            capture_output=True,
            text=True,
            timeout=90,
        )
    except (OSError, subprocess.TimeoutExpired) as error:
        fail(f"benchmark did not complete: {error}")
    if result.returncode != 0:
        fail(f"benchmark exited {result.returncode}: {(result.stderr or result.stdout).strip()[:320]}")
    try:
        report = json.loads(result.stdout)
    except json.JSONDecodeError as error:
        fail(f"benchmark did not return JSON: {error}")

    return verify_report(report, experiment)


def verify_report(report, experiment):
    return verify_matrix(report, experiment, *fixture_matrix(experiment), ROUGHNESSES)


def verify_matrix(report, experiment, expected_hashes, poses, roughnesses):
    proposals = {"visible-normal-mis"} if experiment is not None else PROPOSALS
    tent = experiment in TENT_FLAGS
    fixtures = list(expected_hashes)
    case_count = len(fixtures) * len(poses) * len(roughnesses)
    if report.get("schemaVersion") != 1 or report.get("caseCount") != case_count:
        fail("expected schema 1 and the frozen matrix")
    if report.get("fixtures") != fixtures or report.get("fixtureDimensions") != [64, 32]:
        fail("held-out fixture names or dimensions changed")
    digests = {item.get("name"): item.get("sha256LittleEndianFloat64RGB")
               for item in report.get("fixtureDigests", [])}
    if digests != expected_hashes or len(report["fixtureDigests"]) != len(fixtures) or any(
            (row.get("width"), row.get("height")) != (64, 32) for row in report["fixtureDigests"]):
        fail("held-out synthetic HDR inputs changed")
    if report.get("sampleCountsPerProposal") != SAMPLE_COUNTS or report.get("sequenceShiftsPerCase") != 8:
        fail("sample-count or deterministic sequence matrix changed")
    method = report.get("samplingMethod", "")
    if "bases 2/3" not in method or ("bilinear tent" if tent else "Walker alias") not in method:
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
        **{flag: "Per-case GGX product CDF with overlapping linear tents" for flag in TENT_FLAGS},
    }
    if experiment is not None and not report.get("environmentProposalMode", "").startswith(expected_modes[experiment]):
        fail("experimental environment proposal is not identified")
    fallback = experiment == "--compensated" or tent
    if fallback and report.get("uniformControlFallbackStatus") != "passed":
        fail("uniform HDR control did not exercise baseline fallback")
    if not fallback and report.get("uniformControlFallbackStatus") != "not_run":
        fail("baseline control must disclose that the uniform fallback was not run")
    if not math.isfinite(report.get("proposalTablePreparationMilliseconds", math.nan)) or report[
        "proposalTablePreparationMilliseconds"
    ] < 0:
        fail("proposal table preparation timing is invalid")
    if report.get("tolerance") != FROZEN_TOLERANCE:
        fail("the frozen candidate and oracle tolerance changed")
    if not 0 <= report.get("aliasPDFConsistencyError", math.nan) <= 1e-5:
        fail("environment sample/PDF agreement failed")
    if tent:
        if (report.get("aliasTableBytes") != 0 or report.get("tentTableBytes") != case_count * 64 * 32 * 8
                or type(report.get("peakRSSBeforeEncodingBytes")) is not int
                or type(report.get("tentIntegralError")) not in (int, float)
                or not 0 <= report.get("tentIntegralError", math.nan) <= 1e-8
                or not 0 < report.get("peakRSSBeforeEncodingBytes", math.inf) < 512 * 1024**2):
            fail("tent density integral, table size or process budget")

    measurements = report.get("measurements")
    if not isinstance(measurements, list) or len(measurements) != case_count:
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
        view_name = measurement.get("view")
        if view_name not in poses:
            fail("held-out view identifier changed")
        expected_normal, expected_view, nv = poses[view_name]
        for key, expected in (("normal", expected_normal), ("viewDirection", expected_view)):
            actual = measurement.get(key)
            if not isinstance(actual, list) or len(actual) != 3 or any(
                not math.isclose(float(actual[i]), expected[i], rel_tol=0, abs_tol=1e-8) for i in range(3)
            ):
                fail(f"frozen {key} changed for {measurement.get('view')}")
        if not math.isclose(measurement.get("nDotV", math.nan), nv, rel_tol=0, abs_tol=1e-8):
            fail("frozen N dot V grid changed")
        if measurement.get("metallic") != 1.0 or measurement.get("roughness") not in roughnesses:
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
                if tent and item["samplesPerProposal"] == 1024 and len({
                        tuple(s["radiance"]) for s in sequence_outcomes}) != 8:
                    fail("frozen HDR case repeated a CPU result across shifts")
                if item.get("firstSequence") != sequence_outcomes[0]:
                    fail("first-sequence summary diverged from its full shifted-sequence results")
                if item.get("passingSequences") != sum(sequence_passes):
                    fail("passing sequence count does not match the frozen tolerance")
                key = (proposal, item["samplesPerProposal"])
                verified_passes[key].append(sequence_passes)
                verified_first_outcomes[key].append(sequence_outcomes[0])
    if seen_cases != {
        (fixture, name, roughness)
        for fixture in fixtures for name in poses for roughness in roughnesses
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
    if any(item.get("cases") != case_count for item in summaries):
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
            "Product tent" if tent else "MIS-compensated environment proposal" if experiment == "--compensated"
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
    if tent and (vndf_1024 or metal["status"] != "completed"):
        fail(f"{vndf_1024} shifted misses at 1024. Metal status {metal['status']}")
    if metal["status"] == "completed":
        profiles = metal.get("profiles")
        counts = (64, 512, 1024) if tent else (64, 512)
        expected_profile_count = len(fixtures) * len(proposals) * len(counts)
        if not isinstance(profiles, list) or len(profiles) != expected_profile_count or not metal.get("deviceName"):
            fail("the physical Metal profile matrix is incomplete")
        profile_keys = {(item.get("fixture"), item.get("proposal"), item.get("samplesPerProposal"))
                        for item in profiles}
        if profile_keys != {
            (fixture, proposal, count)
            for fixture in fixtures for proposal in proposals for count in counts
        }:
            fail("Metal profiles do not cover both fixtures, proposals and fixed sample counts")
        for profile in profiles:
            if (profile.get("outputWidth"), profile.get("outputHeight")) != (320, 180):
                fail("Metal profile workload changed")
            if profile.get("samplesPerProposal") not in counts:
                fail("Metal profile sample count changed")
            if profile.get("timingSamples") != 7:
                fail("Metal timing repeat count changed")
            if not math.isfinite(profile.get("medianGPUTimeMilliseconds", math.nan)) or profile["medianGPUTimeMilliseconds"] <= 0:
                fail("invalid Metal GPU timing")
            if not 0 <= profile.get("maximumAbsoluteOutputError", math.inf) <= 0.01:
                fail("Metal output diverged from the CPU candidate")
            if not 0 <= profile.get("maximumRelativeOutputError", math.inf) <= 0.03:
                fail("Metal relative output diverged from the CPU candidate")
            if tent:
                verify_tent_profile(profile, report, poses, roughnesses)
        for profile in profiles:
            print(f"{metal['deviceName']} {profile['fixture']} {profile['proposal']} "
                  f"{profile['samplesPerProposal']}/proposal median GPU "
                  f"{profile['medianGPUTimeMilliseconds']:.4f} ms, max absolute/relative CPU delta "
                  f"{profile['maximumAbsoluteOutputError']:.6g}/{profile['maximumRelativeOutputError']:.6g}")
    elif not metal.get("unavailableReason") or metal.get("profiles") != []:
        fail("unavailable Metal profile must state why it was skipped")

    if experiment is not None:
        name = (
            "product tent" if tent else "MIS-compensated" if experiment == "--compensated"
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
            f"Held-out HDR oracle passed: {case_count} frozen cases and converged references; "
            f"{candidate_label} misses: {vndf_512}/{case_count * 8} at 512 and "
            f"{vndf_1024}/{case_count * 8} at 1,024 samples/proposal. "
            f"Proposal table preparation: {report['proposalTablePreparationMilliseconds']:.3f} ms; "
            f"uniform control fallback: {fallback}. "
            f"Metal profile: {metal['status']}. {qualification}"
        )
    else:
        print(
            f"Held-out HDR oracle passed: {case_count} frozen cases and converged references; "
            f"shifted misses at 512/proposal: NDF {ndf_512}/384, visible-normal {vndf_512}/384; "
            f"at 1,024/proposal: NDF {ndf_1024}/384, visible-normal {vndf_1024}/384. "
            f"Metal profile: {metal['status']}. {qualification}"
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
