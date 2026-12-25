#!/usr/bin/env python3
"""Run bounded, repository-owned parser regression suites and report format coverage."""
from __future__ import annotations

import json
import os
import re
import signal
import subprocess
import tempfile
import time
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[1]
EXECUTION_BUDGET_SECONDS = 300
DIAGNOSTIC_LIMIT_BYTES = 12 * 1024
SUMMARY_PATTERN = re.compile(
    r"Executed\s+(\d+)\s+tests?,\s+with\s+(\d+)\s+failures?", re.IGNORECASE
)

SUITES = (
    {"format": "Vehicle motion checkpoint", "parserEdition": "v1",
     "testSuite": "VehicleControllerTests/test(MovingChassisRoundTripPreservesVelocityAndWheelPhase|VehicleRecordRejectsMismatchedAndInvalidMotionWithoutMutation)"},
    {"format": "Junction checkpoint", "parserEdition": "v1", "testSuite": "IntersectionControlTests"},
    {"format": "NPC decision checkpoint", "parserEdition": "v1", "testSuite": "NPCDecisionCheckpointTests"},
    {"format": "World state group", "parserEdition": "v1", "testSuite": "WorldStateGroupTests"},
    {"format": "World state page", "parserEdition": "v1-v4", "testSuite": "WorldStatePageTests"},
    {
        "format": "SceneDocument JSON",
        "parserEdition": "schema v1",
        "testSuite": "SceneDocumentTests",
    },
    {
        "format": "StreetPack lab JSON",
        "parserEdition": "v1-v2",
        "testSuite": "ScenePackTests",
    },
    {
        "format": "StaticMeshPack JSON",
        "parserEdition": "v1-v5",
        "testSuite": "StaticMeshPackTests",
    },
    {
        "format": "StaticMeshBinaryPack",
        "parserEdition": "v1-v2",
        "testSuite": "StaticMeshBinaryPackTests",
    },
    {
        "format": "SkinnedMeshPack JSON",
        "parserEdition": "v1",
        "testSuite": "SkinnedMeshPackTests",
    },
    {"format": "Scene mesh catalog", "parserEdition": "aggregate admission", "testSuite": "SceneMeshAssetCatalogTests"},
    {"format": "Radiance RGBE", "parserEdition": "unversioned", "testSuite": "RadianceEnvironmentImageTests"},
    {"format": "Raw RGBA8", "parserEdition": "unversioned", "testSuite": "RawRGBA8RasterTests"},
    {"format": "glTF/GLB", "parserEdition": "2.0 static subset",
     "testSuite": "GLTFStaticMeshCompilerTests/test(GLBValidatesChunkStructureAndBinaryPadding|RejectsExternalResourcesTransformsTexturesAndBadRanges|BaseColorImageSubsetRejectsUnsupportedSamplingAlphaAndDecodeBudgets)"},
    {"format": "Shader manifest", "parserEdition": "ABI and library identity",
     "testSuite": "SceneSnapshotShaderLibraryLoaderTests/test(ManifestRejectsWrongABIAndShaderIdentity|RewritingManifestCannotBlessChangedLibrary)"},
)

SKIPPED_FORMATS = (
    {"format": "Metal hardware readback", "parserEdition": "device-specific",
     "reason": "Separate full Swift and Metal checks own shader instantiation and rendering."},
)


def parse_test_summary(output: str) -> tuple[int | None, int | None]:
    """Return the final XCTest executed/failure totals, if SwiftPM reported them."""
    # SwiftPM can run multiple XCTest bundles. Later bundles with no matching
    # tests must not erase the selected bundle's results. Count aggregates
    # once and reject skipped or incomplete summaries, including the last one.
    selected = re.findall(r"Test Suite 'Selected tests' (?:passed|failed)[^\n]*\n\s*([^\n]*)", output)
    if selected:
        matches = [SUMMARY_PATTERN.match(line) for line in selected]
        if any(match is None for match in matches):
            return None, None
        return tuple(sum(int(m.group(i)) for m in matches) for i in (1, 2))
    summaries = list(re.finditer(r"Executed\s+\d+\s+tests?\b", output, re.IGNORECASE))
    if not summaries:
        return None, None
    match = SUMMARY_PATTERN.match(output, summaries[-1].start())
    return tuple(map(int, match.groups())) if match else (None, None)


def classify_suite_result(
    exit_code: int | None,
    tests_run: int | None,
    tests_failed: int | None,
    timed_out: bool,
) -> str:
    if timed_out:
        return "timed_out"
    if (
        exit_code != 0
        or tests_run is None
        or tests_run < 1
        or tests_failed is None
        or tests_failed != 0
    ):
        return "failed"
    return "passed"


def read_diagnostic_tail(output: Any) -> str:
    output.flush()
    output.seek(0, os.SEEK_END)
    size = output.tell()
    output.seek(max(0, size - DIAGNOSTIC_LIMIT_BYTES))
    return output.read().decode("utf-8", errors="replace").strip()


def stop_process(process: subprocess.Popen[bytes]) -> None:
    if os.name == "posix":
        try:
            os.killpg(process.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
    else:
        process.kill()
    process.wait()


def run_suite(suite: dict[str, str], deadline: float, built: bool = False) -> dict[str, Any]:
    base = {
        "format": suite["format"],
        "parserEdition": suite["parserEdition"],
        "testSuite": suite["testSuite"],
        "command": ["swift", "test", "--jobs", "2", *(["--skip-build"] if built else []),
                    "--filter", suite["testSuite"]],
    }
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        return {
            **base,
            "status": "not_run",
            "testsRun": None,
            "testsFailed": None,
            "elapsedSeconds": 0,
            "detail": "The shared execution budget expired before this suite started.",
        }

    started = time.monotonic()
    timed_out = False
    exit_code: int | None = None
    with tempfile.TemporaryFile() as output:
        try:
            process = subprocess.Popen(
                base["command"],
                cwd=ROOT,
                stdout=output,
                stderr=subprocess.STDOUT,
                start_new_session=(os.name == "posix"),
            )
        except OSError as error:
            return {
                **base,
                "status": "failed",
                "testsRun": None,
                "testsFailed": None,
                "elapsedSeconds": round(time.monotonic() - started, 3),
                "detail": f"Could not start SwiftPM: {error}",
            }

        try:
            exit_code = process.wait(timeout=remaining)
        except subprocess.TimeoutExpired:
            timed_out = True
            stop_process(process)
        except BaseException:
            # Swift runs in a separate session and cannot receive the parent's interrupt.
            stop_process(process)
            raise

        diagnostic = read_diagnostic_tail(output)

    tests_run, tests_failed = parse_test_summary(diagnostic)
    status = classify_suite_result(exit_code, tests_run, tests_failed, timed_out)
    if tests_run is not None and tests_run < suite["testSuite"].count("|") + 1:
        status = "failed"
    result: dict[str, Any] = {
        **base,
        "status": status,
        "testsRun": tests_run,
        "testsFailed": tests_failed,
        "elapsedSeconds": round(time.monotonic() - started, 3),
    }
    if timed_out:
        result["detail"] = "The shared execution budget expired; the test process group was stopped."
    elif status == "failed":
        result["detail"] = "SwiftPM failed, reported no tests, or did not provide a complete passing summary."
    if diagnostic and status != "passed":
        result["diagnosticTail"] = diagnostic
    return result


def build_report(results: list[dict[str, Any]], elapsed_seconds: float) -> dict[str, Any]:
    formats_passed = sum(item["status"] == "passed" for item in results)
    formats_run = sum(item["status"] != "not_run" for item in results)
    formats_failed = sum(item["status"] in {"failed", "timed_out"} for item in results)
    formats_not_run = sum(item["status"] == "not_run" for item in results)
    all_test_totals_available = all(
        item["testsRun"] is not None and item["testsFailed"] is not None for item in results
    )
    tests_run = sum(item["testsRun"] or 0 for item in results)
    tests_failed = sum(item["testsFailed"] or 0 for item in results)
    return {
        "schemaVersion": 1,
        "executionBudgetSeconds": EXECUTION_BUDGET_SECONDS,
        "elapsedSeconds": round(elapsed_seconds, 3),
        "supportedFormats": results,
        "skippedFormats": list(SKIPPED_FORMATS),
        "summary": {
            "formatsRun": formats_run,
            "formatsPassed": formats_passed,
            "formatsFailed": formats_failed,
            "formatsNotRun": formats_not_run,
            "testsRun": tests_run if all_test_totals_available else None,
            "testsPassed": tests_run - tests_failed if all_test_totals_available else None,
            "testsFailed": tests_failed if all_test_totals_available else None,
            "testTotalsComplete": all_test_totals_available,
            "skippedEntries": len(SKIPPED_FORMATS),
        },
    }


def main() -> int:
    started = time.monotonic()
    deadline = started + EXECUTION_BUDGET_SECONDS
    results = []
    built = False
    for suite in SUITES:
        result = run_suite(suite, deadline, built)
        results.append(result)
        built = built or result["status"] == "passed"
    report = build_report(results, time.monotonic() - started)
    print(json.dumps(report, indent=2, sort_keys=True))
    summary = report["summary"]
    return 0 if (
        summary["formatsFailed"] == 0
        and summary["formatsNotRun"] == 0
        and summary["testTotalsComplete"]
    ) else 1


def terminate(signum, frame):
    raise SystemExit(128 + signum)


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, terminate)
    raise SystemExit(main())
