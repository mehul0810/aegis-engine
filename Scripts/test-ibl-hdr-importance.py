#!/usr/bin/env python3
"""Regression gate for the CPU arbitrary-HDR importance-sampling report."""

from __future__ import annotations

import json
import math
import subprocess
import sys


def fail(message: str) -> None:
    raise SystemExit(f"HDR importance regression failed: {message}")


def main() -> int:
    if len(sys.argv) != 2 or not sys.argv[1] or sys.argv[1].startswith("--"):
        fail("usage: test-ibl-hdr-importance.py /path/to/aegis-benchmark")

    try:
        result = subprocess.run(
            [sys.argv[1], "--ibl-hdr-importance-report"],
            check=False,
            capture_output=True,
            text=True,
            timeout=45,
        )
    except (OSError, subprocess.TimeoutExpired) as error:
        fail(f"benchmark did not complete: {error}")
    if result.returncode != 0:
        fail(f"benchmark exited {result.returncode}: {result.stderr.strip()}")

    try:
        report = json.loads(result.stdout)
    except json.JSONDecodeError as error:
        fail(f"benchmark did not return JSON: {error}")

    if report.get("schemaVersion") != 1 or report.get("fixtureCount") != 3:
        fail("unexpected report schema or fixture count")
    if set(report.get("fixtures", [])) != {"city-dusk", "gallery-panels", "uniform-control"}:
        fail("expected two detailed synthetic HDR maps and a uniform calibration control")
    if report.get("fixtureDimensions") != [64, 32] or report.get("caseCount") != 96:
        fail("the bounded moving-view/material matrix changed unexpectedly")
    if "not a runtime or GPU performance result" not in report.get("scope", ""):
        fail("the report must keep CPU research separate from runtime/GPU evidence")

    for metric in ("aliasPMFSum", "aliasReconstructionError", "aliasPDFConsistencyError"):
        value = report.get(metric)
        if not isinstance(value, (int, float)) or not math.isfinite(value):
            fail(f"invalid alias metric: {metric}")
    if abs(report["aliasPMFSum"] - 1) > 1e-6:
        fail("alias PMF does not normalize")
    if report["aliasReconstructionError"] > 1e-6 or report["aliasPDFConsistencyError"] > 1e-5:
        fail("alias table probability reconstruction or sample PDF diverged")
    if not isinstance(report.get("sourceMapBytesRGBA16F"), int) or report["sourceMapBytesRGBA16F"] > 64 * 1024:
        fail("source map budget exceeded")
    if not isinstance(report.get("aliasTableBytes"), int) or report["aliasTableBytes"] > 128 * 1024:
        fail("alias table budget exceeded")

    measurements = report.get("measurements")
    if not isinstance(measurements, list) or len(measurements) != 96:
        fail("measurement list is incomplete")
    for measurement in measurements:
        if measurement.get("referenceConverged") is not True:
            fail("an independent hemisphere oracle failed to converge")
        reference = measurement.get("reference")
        if not isinstance(reference, list) or len(reference) != 3 or not all(
            isinstance(channel, (int, float)) and math.isfinite(channel) for channel in reference
        ):
            fail("invalid oracle radiance")

    summaries = report.get("summaries")
    if not isinstance(summaries, list):
        fail("candidate summaries are missing")
    by_count = {summary.get("samplesPerProposal"): summary for summary in summaries}
    if set(by_count) != {64, 256, 512, 1_024, 16_384, 65_536}:
        fail("the fixed sample-count comparison changed unexpectedly")
    for count, maximum_misses in ((1_024, 0), (16_384, 0), (65_536, 0)):
        summary = by_count[count]
        if summary.get("cases") != 96 or summary.get("misses") > maximum_misses:
            fail(f"quality gate failed at {count} samples per proposal")
    if by_count[1_024].get("sequenceVariantsPerCase") != 8 or by_count[1_024].get("sequenceVariantMisses") != 0:
        fail("the 1,024-sample quality gate did not hold across all eight sequence shifts")
    if by_count[64].get("misses", 0) == 0:
        fail("coverage no longer demonstrates the quality/per-sample-cost tradeoff")
    if by_count[65_536]["meanMaximumAbsoluteError"] >= by_count[16_384]["meanMaximumAbsoluteError"]:
        fail("higher sampling budget did not reduce measured mean error")

    print(
        "HDR MIS oracle passed: 96 cases, alias/PDF checks passed; "
        "1,024 samples per proposal passed across eight sequence shifts while 64 remained below the gate."
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
