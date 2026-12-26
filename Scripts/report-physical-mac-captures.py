#!/usr/bin/env python3
"""Validate and summarize a three-run physical-Mac performance capture bundle."""

from __future__ import annotations

import argparse
import csv
from datetime import datetime, timedelta
import hashlib
import io
import json
import math
import os
from pathlib import Path, PurePosixPath
import re
import stat
import statistics
import sys
import tempfile
from typing import Any
from uuid import UUID
import zlib

SCHEMA_VERSION = 1
QUALIFICATION_SCHEMA_VERSION = 1
ADAPTIVE_SCHEMA_VERSION = 2
ADAPTIVE_CAPTURE_CONTRACT_VERSION = 1
RUN_NAMES = ("run-01", "run-02", "run-03")
FIXED_OUTPUT_PIXELS = (3840, 2160)
WARMUP_SECONDS = 60
MEASURED_SECONDS = 180
WINDOW_START = float(WARMUP_SECONDS)
WINDOW_END = float(WARMUP_SECONDS + MEASURED_SECONDS)
MAX_JSON_BYTES = 1_048_576
MAX_CSV_BYTES = 16 * 1_048_576
MAX_CSV_ROWS = 100_000
MAX_JSON_NESTING_DEPTH = 64
MAX_DECODED_PNG_BYTES = 64 * 1_048_576
MAX_REPORT_BYTES = 1_048_576
SHA256 = re.compile(r"^[0-9a-f]{64}$", re.ASCII)
COMMIT = re.compile(r"^[0-9a-f]{40}$", re.ASCII)
TOKEN = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$", re.ASCII)
THERMAL_STATES = {"nominal", "fair", "serious", "critical"}
THERMAL_RANK = {state: index for index, state in enumerate(("nominal", "fair", "serious", "critical"))}
CSV_HEADERS = {
    "rendered-frames.csv": ["frame_id", "elapsed_seconds", "cpu_ms", "gpu_ms", "internal_width", "internal_height",
                            "output_width", "output_height", "internal_pixel_sha256", "output_pixel_sha256"],
    "presentations.csv": ["presentation_id", "frame_id", "presented_at_seconds"],
    "route-frame-identities.csv": ["record_type", "record_id", "frame_id", "route_frame_id_sha256"],
    "offscreen.csv": ["sample_id", "elapsed_seconds", "cpu_ms", "gpu_ms"],
    "resource-samples.csv": ["sample_id", "elapsed_seconds", "process_bytes", "metal_bytes", "thermal_state"],
}
ADAPTIVE_CSV_HEADERS = {
    **CSV_HEADERS,
    "rendered-frames.csv": [
        *CSV_HEADERS["rendered-frames.csv"],
        "internal_tier_id", "transition_reason", "output_mode", "reconstruction_method", "presentation_token",
        "gpu_completed_at_route_seconds",
    ],
}
ADAPTIVE_INTERNAL_TIERS = [
    {"id": "balanced_1920x1080", "width": 1920, "height": 1080, "qualityRank": 0},
    {"id": "quality_2560x1440", "width": 2560, "height": 1440, "qualityRank": 1},
]
ADAPTIVE_SWITCHING = {"minimumTierDwellSeconds": 5.0, "maximumTierTransitions": 36,
                      "maximumVisualSamples": 2, "maximumVisualSampleDrainSeconds": 5.0}
ADAPTIVE_PRESENTATION_CSV_HEADERS = [*CSV_HEADERS["presentations.csv"], "presentation_token"]
VISUAL_SAMPLE_CSV_HEADERS = [
    "sample_id", "capture_id", "frame_id", "route_frame_id_sha256", "presentation_token",
    "sampled_at_seconds", "internal_tier_id", "internal_width", "internal_height",
    "output_width", "output_height", "output_mode", "reconstruction_method",
    "internal_pixel_sha256", "output_pixel_sha256",
]
ADAPTIVE_TRANSITION_REASONS = {"initial", "reduceInternalResolution", "restoreInternalResolution"}
FRAME_LEDGER_CLOCK_DOMAINS = {
    "routeElapsed": "host-monotonic-seconds-from-route-start",
    "cpu": "host-monotonic-seconds-duration-source",
    "gpu": "metal-command-buffer-gpu-seconds",
    "presentation": "host-monotonic-seconds-from-route-start",
}
FRAME_LEDGER_EVIDENCE_KEYS = {
    "schemaVersion", "inputSha256", "evidenceScope", "hostProfile", "source", "hardwareReportSha256",
    "routeSha256", "workloadSha256", "protocol", "target", "clockDomains", "window", "counts",
    "diagnostics", "captureEvidenceComplete", "performanceTargets", "outputSha256",
}
ADAPTIVE_FRAME_LEDGER_EVIDENCE_KEYS = FRAME_LEDGER_EVIDENCE_KEYS | {"captureId", "capturePolicy", "tierUsage"}
FRAME_LEDGER_COUNT_KEYS = {
    "acceptedSubmissions", "excludedSubmissions", "invalidTimestamps", "invalidPairs", "segmentBreaks",
    "offscreenSamples", "renderedFrames", "presentationRequests", "callbacksReceived", "callbacksJoined",
    "callbacksMissing", "callbackReceiptOrderDisorderCount", "presentations", "repeatedFramePresentations",
}
ADAPTIVE_FRAME_LEDGER_COUNT_KEYS = FRAME_LEDGER_COUNT_KEYS | {"visualSamples"}
PROFILES = {
    "m1_max_32gb": {"gpu_pattern": re.compile(r"\bM1 Max\b", re.I), "memory_gib": 32,
                     "target_fps": 60, "output_mode": "native"},
    "base_m1_8gb": {"gpu_pattern": re.compile(r"\bM1\b(?!.*\bMax\b)", re.I), "memory_gib": 8,
                    "target_fps": 30, "output_mode": "reconstructed"},
}
ADAPTIVE_PROFILE_HOSTS = {
    "m1_max_32gb_adaptive_4k60": "m1_max_32gb",
    "m1_max_32gb_8gib_game_footprint": "m1_max_32gb",
}
GAME_PROCESS_FOOTPRINT_LIMIT_BYTES = 8 * 1024 ** 3


class BundleError(ValueError):
    pass


class MissingEvidenceError(BundleError):
    pass


def _pairs_without_duplicates(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
    result: dict[str, Any] = {}
    for key, value in pairs:
        if key in result:
            raise BundleError(f"duplicate JSON key: {key}")
        result[key] = value
    return result


def _reject_json_constant(value: str) -> None:
    raise BundleError(f"invalid JSON numeric constant: {value}")


def _read_bounded(path: Path, maximum_bytes: int) -> bytes:
    """Read a regular, stable artifact without following a replaced final path."""
    limit = "1 MiB" if maximum_bytes == MAX_JSON_BYTES else (
        "64 MiB" if maximum_bytes == 64 * 1_048_576 else f"{maximum_bytes} bytes")
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(fd, "rb") as handle:
            before = os.fstat(handle.fileno())
            if not stat.S_ISREG(before.st_mode):
                raise BundleError(f"{path.name} must refer to a regular file")
            if before.st_size > maximum_bytes:
                raise BundleError(f"{path.name} exceeds {limit}")
            raw = handle.read(maximum_bytes + 1)
            after = os.fstat(handle.fileno())
        final = path.lstat()
    except OSError as error:
        raise BundleError(f"cannot read {path.name}: {error}") from error
    if len(raw) > maximum_bytes:
        raise BundleError(f"{path.name} exceeds {limit}")
    def identity(info: os.stat_result) -> tuple[int, ...]:
        return info.st_dev, info.st_ino, info.st_mode, info.st_size, info.st_mtime_ns, info.st_ctime_ns
    if len(raw) != before.st_size or identity(before) != identity(after) or identity(after) != identity(final):
        raise BundleError(f"{path.name} changed during evidence read")
    return raw


def _read_json(path: Path) -> dict[str, Any]:
    return _parse_json(path, _read_bounded(path, MAX_JSON_BYTES))


def _parse_json(path: Path, raw: bytes) -> dict[str, Any]:
    if len(raw) > MAX_JSON_BYTES:
        raise BundleError(f"{path.name} exceeds 1 MiB")
    try:
        text = raw.decode("utf-8")
        depth = 0
        in_string = False
        escaped = False
        for character in text:
            if in_string:
                if escaped:
                    escaped = False
                elif character == "\\":
                    escaped = True
                elif character == '"':
                    in_string = False
                continue
            if character == '"':
                in_string = True
            elif character in "[{":
                depth += 1
                if depth > MAX_JSON_NESTING_DEPTH:
                    raise BundleError(f"{path.name} nesting exceeds {MAX_JSON_NESTING_DEPTH}")
            elif character in "]}":
                depth -= 1
        value = json.loads(text, object_pairs_hook=_pairs_without_duplicates,
                           parse_constant=_reject_json_constant)
        pending = [value]
        while pending:
            item = pending.pop()
            if isinstance(item, str):
                item.encode("utf-8")
            elif isinstance(item, dict):
                pending.extend(item.keys())
                pending.extend(item.values())
            elif isinstance(item, list):
                pending.extend(item)
            elif isinstance(item, float) and not math.isfinite(item):
                raise BundleError(f"{path.name} contains a number outside the finite range")
    except BundleError:
        raise
    except (UnicodeError, RecursionError, ValueError) as error:
        raise BundleError(f"{path.name} is not valid UTF-8 JSON: {error}") from error
    if not isinstance(value, dict):
        raise BundleError(f"{path.name} must contain a JSON object")
    return value


def _required_object(value: Any, label: str) -> dict[str, Any]:
    if not isinstance(value, dict):
        raise BundleError(f"{label} must be an object")
    return value


def _require_keys(value: dict[str, Any], expected: set[str], label: str) -> None:
    actual = set(value)
    if actual != expected:
        missing = sorted(expected - actual)
        extra = sorted(actual - expected)
        detail = []
        if missing:
            detail.append("missing " + ", ".join(missing))
        if extra:
            detail.append("unknown " + ", ".join(extra))
        raise BundleError(f"{label} fields must match schema v1 ({'; '.join(detail)})")


def _required_string(value: Any, label: str, maximum: int = 2048) -> str:
    if not isinstance(value, str) or not value.strip() or len(value) > maximum:
        raise BundleError(f"{label} must be a non-empty string of at most {maximum} characters")
    return value


def _parse_route_start_utc(value: Any, label: str = "capturedAtUTC") -> datetime:
    text = _required_string(value, label, 64)
    utc_timestamp = r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]{1,6})?(?:Z|\+00:00)"
    if re.fullmatch(utc_timestamp, text) is None:
        raise BundleError(f"{label} must be an ISO-8601 UTC timestamp")
    try:
        return datetime.fromisoformat(text[:-1] + "+00:00" if text.endswith("Z") else text)
    except ValueError as error:
        raise BundleError(f"{label} must be an ISO-8601 UTC timestamp") from error


def _required_int(value: Any, label: str, minimum: int = 0) -> int:
    if type(value) is not int or value < minimum:
        raise BundleError(f"{label} must be an integer >= {minimum}")
    return value


def _validate_adaptive_policy(value: Any, label: str = "renderPolicy") -> dict[str, Any]:
    policy = _required_object(value, label)
    _require_keys(policy, {"contractVersion", "internalTiers", "minimumTierDwellSeconds", "maximumTierTransitions",
                           "maximumVisualSamples", "maximumVisualSampleDrainSeconds"}, label)
    if type(policy.get("contractVersion")) is not int or policy["contractVersion"] != ADAPTIVE_CAPTURE_CONTRACT_VERSION:
        raise BundleError(f"{label}.contractVersion must be {ADAPTIVE_CAPTURE_CONTRACT_VERSION}")
    if policy.get("internalTiers") != ADAPTIVE_INTERNAL_TIERS:
        raise BundleError(f"{label}.internalTiers must match the frozen adaptive M1 Max tier set")
    dwell = _required_number(policy.get("minimumTierDwellSeconds"), f"{label}.minimumTierDwellSeconds")
    transitions = _required_int(policy.get("maximumTierTransitions"), f"{label}.maximumTierTransitions")
    sample_count = _required_int(policy.get("maximumVisualSamples"), f"{label}.maximumVisualSamples", 1)
    drain = _required_number(policy.get("maximumVisualSampleDrainSeconds"),
                             f"{label}.maximumVisualSampleDrainSeconds")
    if (dwell != ADAPTIVE_SWITCHING["minimumTierDwellSeconds"]
            or transitions != ADAPTIVE_SWITCHING["maximumTierTransitions"]
            or sample_count != ADAPTIVE_SWITCHING["maximumVisualSamples"]
            or drain != ADAPTIVE_SWITCHING["maximumVisualSampleDrainSeconds"]):
        raise BundleError(f"{label} switching and visual-sample bounds do not match the frozen adaptive contract")
    return {"contractVersion": ADAPTIVE_CAPTURE_CONTRACT_VERSION,
            "internalTiers": ADAPTIVE_INTERNAL_TIERS,
            "minimumTierDwellSeconds": dwell, "maximumTierTransitions": transitions,
            "maximumVisualSamples": sample_count, "maximumVisualSampleDrainSeconds": drain}


def _required_number(value: Any, label: str, minimum: float = 0.0) -> float:
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        raise BundleError(f"{label} must be a finite number >= {minimum}")
    try:
        number = float(value)
    except OverflowError as error:
        raise BundleError(f"{label} must be a finite number >= {minimum}") from error
    if not math.isfinite(number) or number < minimum:
        raise BundleError(f"{label} must be a finite number >= {minimum}")
    return number


def _safe_file(root: Path, relative: Any, label: str, maximum_bytes: int) -> Path:
    text = _required_string(relative, label, 256)
    rel = PurePosixPath(text)
    if rel.is_absolute() or any(part in {"", ".", ".."} for part in rel.parts):
        raise BundleError(f"{label} must be a safe bundle-relative path")
    candidate = root.joinpath(*rel.parts)
    try:
        resolved = candidate.resolve(strict=True)
        resolved.relative_to(root.resolve(strict=True))
    except FileNotFoundError as error:
        if candidate.is_symlink():
            raise BundleError(f"{label} must not use a dangling symlink") from error
        raise MissingEvidenceError(f"{label} is missing") from error
    except (OSError, RuntimeError, ValueError) as error:
        raise BundleError(f"{label} is missing or escapes the bundle") from error
    current = root
    for part in rel.parts:
        current = current / part
        if current.is_symlink():
            raise BundleError(f"{label} must not use symlinks")
    if not resolved.is_file():
        raise BundleError(f"{label} must refer to a regular file")
    size = resolved.stat().st_size
    if size > maximum_bytes:
        raise BundleError(f"{label} exceeds {maximum_bytes} bytes")
    return resolved


def _safe_directory(root: Path, relative: Any, label: str) -> Path:
    text = _required_string(relative, label, 256)
    rel = PurePosixPath(text)
    if rel.is_absolute() or any(part in {"", ".", ".."} for part in rel.parts):
        raise BundleError(f"{label} must be a safe bundle-relative directory")
    candidate = root.joinpath(*rel.parts)
    try:
        resolved = candidate.resolve(strict=True)
        resolved.relative_to(root.resolve(strict=True))
    except FileNotFoundError as error:
        raise MissingEvidenceError(f"{label} is missing") from error
    except (OSError, RuntimeError, ValueError) as error:
        raise BundleError(f"{label} is missing or escapes the bundle") from error
    current = root
    for part in rel.parts:
        current = current / part
        if current.is_symlink():
            raise BundleError(f"{label} must not use symlinks")
    if not resolved.is_dir():
        raise BundleError(f"{label} must refer to a directory")
    return resolved


def _sha256(path: Path, maximum_bytes: int) -> str:
    return hashlib.sha256(_read_bounded(path, maximum_bytes)).hexdigest()


def _validate_sha(value: Any, label: str) -> str:
    text = _required_string(value, label, 64)
    if not SHA256.fullmatch(text):
        raise BundleError(f"{label} must be a lowercase SHA-256 hex digest")
    return text


def _read_csv(root: Path, name: str, *, allow_empty: bool = False,
              expected_header: list[str] | None = None, expected_sha: str | None = None,
              allowed_empty_fields: set[str] | None = None,
              expected_binding: str = "resource-binding.json") -> list[dict[str, str]]:
    path = _safe_file(root, name, name, MAX_CSV_BYTES)
    try:
        raw = _read_bounded(path, MAX_CSV_BYTES)
        if expected_sha is not None and hashlib.sha256(raw).hexdigest() != expected_sha:
            raise BundleError(f"{name} does not match {expected_binding}")
        text = raw.decode("utf-8")
    except (OSError, UnicodeDecodeError) as error:
        raise BundleError(f"{name} must be readable UTF-8 CSV: {error}") from error
    reader = csv.reader(io.StringIO(text, newline=""), strict=True)
    try:
        header = next(reader)
    except (StopIteration, csv.Error) as error:
        raise BundleError(f"{name} has no valid header") from error
    required_header = expected_header or CSV_HEADERS[name]
    if header != required_header:
        raise BundleError(f"{name} columns must be exactly: {','.join(required_header)}")
    rows: list[dict[str, str]] = []
    try:
        for row in reader:
            if len(rows) >= MAX_CSV_ROWS:
                raise BundleError(f"{name} exceeds {MAX_CSV_ROWS} data rows")
            if len(row) != len(header) or any(
                    value == "" and header[index] not in (allowed_empty_fields or set())
                    for index, value in enumerate(row)):
                raise BundleError(f"{name} line {reader.line_num} has missing or extra fields")
            rows.append(dict(zip(header, row)))
    except csv.Error as error:
        raise BundleError(f"{name} has malformed CSV: {error}") from error
    if not rows and not allow_empty:
        raise MissingEvidenceError(f"{name} contains no samples")
    return rows


def _read_ledger_offscreen_csv(run_root: Path, expected_count: int) -> list[dict[str, str]]:
    """Read optional offscreen diagnostics while keeping their declared count strict."""
    path = run_root / "offscreen.csv"
    if not path.exists() and not path.is_symlink():
        if expected_count == 0:
            return []
        raise MissingEvidenceError("offscreen.csv is missing")
    return _read_csv(run_root, "offscreen.csv", allow_empty=expected_count == 0)


def _csv_int(row: dict[str, str], name: str, label: str, minimum: int = 0) -> int:
    value = row[name]
    if len(value) > 20 or not re.fullmatch(r"(?:0|[1-9][0-9]*)", value, re.ASCII):
        raise BundleError(f"{label} must be a nonnegative integer")
    number = int(value)
    if number < minimum:
        raise BundleError(f"{label} must be >= {minimum}")
    return number


def _csv_number(row: dict[str, str], name: str, label: str, minimum: float = 0.0) -> float:
    if len(row[name]) > 64:
        raise BundleError(f"{label} must be a finite number >= {minimum}")
    try:
        value = float(row[name])
    except ValueError as error:
        raise BundleError(f"{label} must be a finite number >= {minimum}") from error
    if not math.isfinite(value) or value < minimum:
        raise BundleError(f"{label} must be a finite number >= {minimum}")
    return value


def _read_frame_ledger(run_root: Path, relative: Any, manifest: dict[str, Any], capture: dict[str, Any],
                       window: dict[str, Any], source: dict[str, Any], settings_sha: str,
                       hardware_sha: str, route_sha: str) -> dict[str, Any]:
    ledger_root = _safe_directory(run_root, relative, "frameLedgerPath")
    evidence_path = _safe_file(ledger_root, "producer-evidence.json", "producer-evidence.json", MAX_JSON_BYTES)
    evidence_raw = _read_bounded(evidence_path, MAX_JSON_BYTES)
    evidence = _parse_json(evidence_path, evidence_raw)
    version = evidence.get("schemaVersion")
    if type(version) is not int or version not in {SCHEMA_VERSION, ADAPTIVE_SCHEMA_VERSION}:
        raise BundleError("producer-evidence.json schemaVersion must be 1 or 2")
    expected_evidence_keys = ADAPTIVE_FRAME_LEDGER_EVIDENCE_KEYS if version == ADAPTIVE_SCHEMA_VERSION \
        else FRAME_LEDGER_EVIDENCE_KEYS
    _require_keys(evidence, expected_evidence_keys, "producer-evidence.json")
    _validate_sha(evidence.get("inputSha256"), "producer evidence.inputSha256")
    scope = _required_string(evidence.get("evidenceScope"), "producer evidence.evidenceScope", 32)
    if scope not in {"physical", "synthetic"}:
        raise BundleError("producer evidence.evidenceScope must be physical or synthetic")
    evidence_host_profile = _required_string(evidence.get("hostProfile"), "producer evidence.hostProfile", 64)
    synthetic_host_mismatch = scope == "synthetic" and evidence_host_profile == "synthetic"
    if scope == "physical" and evidence_host_profile != manifest["hostProfile"]:
        raise BundleError("physical producer evidence.hostProfile does not match run.json")
    if scope == "synthetic" and evidence_host_profile not in {"synthetic", manifest["hostProfile"]}:
        raise BundleError("synthetic producer evidence host profile is unsupported")
    if evidence_host_profile != manifest["hostProfile"] and not synthetic_host_mismatch:
        raise BundleError("producer evidence.hostProfile does not match run.json")

    evidence_source = _required_object(evidence.get("source"), "producer evidence.source")
    _require_keys(evidence_source, {"commit", "buildId", "binarySha256", "toolchain"}, "producer evidence.source")
    for key in ("commit", "buildId", "binarySha256", "toolchain"):
        if evidence_source.get(key) != source[key]:
            raise BundleError(f"producer evidence.source.{key} does not match run.json")
    _validate_sha(evidence.get("hardwareReportSha256"), "producer evidence.hardwareReportSha256")
    if evidence["hardwareReportSha256"] != hardware_sha:
        raise BundleError("producer evidence.hardwareReportSha256 does not match hardware-report.json")
    _validate_sha(evidence.get("routeSha256"), "producer evidence.routeSha256")
    if evidence["routeSha256"] != route_sha:
        raise BundleError("producer evidence.routeSha256 does not match run.json")
    _validate_sha(evidence.get("workloadSha256"), "producer evidence.workloadSha256")
    if evidence["workloadSha256"] != settings_sha:
        raise BundleError("producer evidence.workloadSha256 does not match workload.settingsSha256")

    protocol = _required_object(evidence.get("protocol"), "producer evidence.protocol")
    _require_keys(protocol, {"warmupSeconds", "measuredSeconds"}, "producer evidence.protocol")
    if protocol != {"warmupSeconds": WARMUP_SECONDS, "measuredSeconds": MEASURED_SECONDS}:
        raise BundleError("producer evidence.protocol does not match the capture protocol")
    target = _required_object(evidence.get("target"), "producer evidence.target")
    adaptive_policy = None
    capture_id = None
    if version == ADAPTIVE_SCHEMA_VERSION:
        _require_keys(target, {"targetFPS", "outputMode", "outputWidth", "outputHeight", "reconstructionMethod"},
                      "producer evidence.target")
        expected_target = {key: capture[key] for key in
                           ("targetFPS", "outputMode", "outputWidth", "outputHeight", "reconstructionMethod")}
        adaptive_policy = _validate_adaptive_policy(evidence.get("capturePolicy"), "producer evidence.capturePolicy")
        capture_id = _required_string(evidence.get("captureId"), "producer evidence.captureId", 36)
        try:
            if str(UUID(capture_id)) != capture_id:
                raise ValueError
        except ValueError as error:
            raise BundleError("producer evidence.captureId must be a canonical lowercase UUID") from error
        if manifest.get("hostProfile") != "m1_max_32gb" or capture["outputMode"] != "reconstructed" \
                or capture["targetFPS"] != 60 or (capture["outputWidth"], capture["outputHeight"]) != (3840, 2160):
            raise BundleError("adaptive frame-ledger v2 requires reconstructed M1 Max 4K/60 output")
        if (capture["internalWidth"], capture["internalHeight"]) not in {
                (tier["width"], tier["height"]) for tier in adaptive_policy["internalTiers"]}:
            raise BundleError("capture initial internal resolution must be a declared adaptive tier")
        if adaptive_policy["maximumVisualSamples"] != ADAPTIVE_SWITCHING["maximumVisualSamples"]:
            raise BundleError("adaptive capture visual sample bound is unsupported")
        if adaptive_policy["maximumVisualSampleDrainSeconds"] != ADAPTIVE_SWITCHING["maximumVisualSampleDrainSeconds"]:
            raise BundleError("adaptive capture visual sample drain bound is unsupported")
    else:
        _require_keys(target, {"targetFPS", "outputMode", "internalWidth", "internalHeight", "outputWidth", "outputHeight"},
                      "producer evidence.target")
        expected_target = {"targetFPS": capture["targetFPS"], "outputMode": capture["outputMode"],
                           "internalWidth": capture["internalWidth"], "internalHeight": capture["internalHeight"],
                           "outputWidth": capture["outputWidth"], "outputHeight": capture["outputHeight"]}
    if target != expected_target:
        raise BundleError("producer evidence.target does not match capture settings")
    clocks = _required_object(evidence.get("clockDomains"), "producer evidence.clockDomains")
    _require_keys(clocks, set(FRAME_LEDGER_CLOCK_DOMAINS), "producer evidence.clockDomains")
    if clocks != FRAME_LEDGER_CLOCK_DOMAINS:
        raise BundleError("producer evidence.clockDomains does not match the frame-ledger clock contract")
    evidence_window = _required_object(evidence.get("window"), "producer evidence.window")
    _require_keys(evidence_window, {"startSeconds", "endSeconds"}, "producer evidence.window")
    if evidence_window != {"startSeconds": window["startSeconds"], "endSeconds": window["endSeconds"]}:
        raise BundleError("producer evidence.window does not match captureWindow")

    counts = _required_object(evidence.get("counts"), "producer evidence.counts")
    count_keys = ADAPTIVE_FRAME_LEDGER_COUNT_KEYS if version == ADAPTIVE_SCHEMA_VERSION else FRAME_LEDGER_COUNT_KEYS
    _require_keys(counts, count_keys, "producer evidence.counts")
    for key in count_keys:
        _required_int(counts.get(key), f"producer evidence.counts.{key}")
    if counts["acceptedSubmissions"] == 0 or counts["renderedFrames"] == 0:
        raise MissingEvidenceError("producer evidence must contain measured submissions and rendered frames")
    diagnostics = evidence.get("diagnostics")
    if not isinstance(diagnostics, list):
        raise BundleError("producer evidence.diagnostics must be an array")
    for index, diagnostic_value in enumerate(diagnostics):
        diagnostic = _required_object(diagnostic_value, f"producer evidence.diagnostics[{index}]")
        _require_keys(diagnostic, {"code", "count"}, f"producer evidence.diagnostics[{index}]")
        _required_string(diagnostic.get("code"), f"producer evidence.diagnostics[{index}].code", 128)
        _required_int(diagnostic.get("count"), f"producer evidence.diagnostics[{index}].count", 1)
    if evidence.get("captureEvidenceComplete") is not True or diagnostics:
        raise MissingEvidenceError("producer frame-ledger evidence is incomplete")
    if evidence.get("performanceTargets") != "unverified":
        raise BundleError("producer evidence.performanceTargets must remain unverified")

    output_hashes = _required_object(evidence.get("outputSha256"), "producer evidence.outputSha256")
    output_hash_keys = {"renderedFrames", "presentations", "routeFrameIdentities"}
    if version == ADAPTIVE_SCHEMA_VERSION:
        output_hash_keys.add("visualSamples")
    _require_keys(output_hashes, output_hash_keys, "producer evidence.outputSha256")
    output_files = {
        "renderedFrames": "rendered-frames.csv",
        "presentations": "presentations.csv",
        "routeFrameIdentities": "route-frame-identities.csv",
    }
    if version == ADAPTIVE_SCHEMA_VERSION:
        output_files["visualSamples"] = "visual-samples.csv"
    for key, filename in output_files.items():
        digest = _validate_sha(output_hashes.get(key), f"producer evidence.outputSha256.{key}")
        path = _safe_file(ledger_root, filename, filename, MAX_CSV_BYTES)
        if _sha256(path, MAX_CSV_BYTES) != digest:
            raise BundleError(f"producer evidence.outputSha256.{key} does not match {filename}")
    return {"directory": ledger_root, "evidence": evidence, "evidenceSha256": hashlib.sha256(evidence_raw).hexdigest(),
            "schemaVersion": version, "capturePolicy": adaptive_policy, "captureId": capture_id}


def _validate_frame_ledger_rows(ledger: dict[str, Any], evidence_counts: dict[str, int],
                                rendered: dict[int, dict[str, Any]], presented_rows: list[dict[str, str]],
                                offscreen_count: int, repeated_frame_presentations: int) -> dict[int, str]:
    counts = ledger["evidence"]["counts"]
    expected = {
        "acceptedSubmissions": evidence_counts["acceptedSubmissions"],
        "excludedSubmissions": evidence_counts["excludedSubmissions"],
        "invalidTimestamps": evidence_counts["invalidTimestamps"],
        "invalidPairs": evidence_counts["invalidPairs"],
        "segmentBreaks": evidence_counts["segmentBreaks"],
        "offscreenSamples": offscreen_count,
        "renderedFrames": len(rendered),
        "callbacksReceived": evidence_counts["callbacksReceived"],
        "callbacksMissing": evidence_counts["callbacksMissing"],
        "presentations": len(presented_rows),
        "repeatedFramePresentations": repeated_frame_presentations,
    }
    for key, value in expected.items():
        if counts[key] != value:
            raise BundleError(f"producer evidence.counts.{key} does not match capture evidence")
    if (counts["presentationRequests"] != counts["acceptedSubmissions"]
            or counts["callbacksJoined"] != len(presented_rows)
            or counts["callbacksReceived"] != counts["callbacksJoined"]
            or counts["callbacksMissing"] != 0
            or any(counts[key] != 0 for key in ("excludedSubmissions", "invalidTimestamps", "invalidPairs", "segmentBreaks"))):
        raise BundleError("producer evidence counts do not reconcile complete frame and presentation rows")

    identity_rows = _read_csv(ledger["directory"], "route-frame-identities.csv",
                              expected_sha=ledger["evidence"]["outputSha256"]["routeFrameIdentities"],
                              expected_binding="producer evidence.outputSha256.routeFrameIdentities")
    if len(identity_rows) != len(rendered) + len(presented_rows):
        raise BundleError("route-frame-identities.csv row count does not match the frame ledgers")
    frame_digests: dict[int, str] = {}
    ordered_frame_ids = sorted(rendered)
    for index, frame_id in enumerate(ordered_frame_ids):
        row = identity_rows[index]
        if row["record_type"] != "render":
            raise BundleError("route-frame-identities.csv render rows must precede presentation rows")
        if (_csv_int(row, "record_id", "route identity render record_id", 1) != frame_id
                or _csv_int(row, "frame_id", "route identity render frame_id", 1) != frame_id):
            raise BundleError("route-frame-identities.csv render identity does not match rendered-frames.csv")
        frame_digests[frame_id] = _validate_sha(row.get("route_frame_id_sha256"),
                                                "route identity render route_frame_id_sha256")
    for offset, presentation in enumerate(presented_rows, start=len(rendered)):
        row = identity_rows[offset]
        presentation_id = _csv_int(presentation, "presentation_id", "presentation_id", 1)
        frame_id = _csv_int(presentation, "frame_id", "presented frame_id", 1)
        if row["record_type"] != "presentation":
            raise BundleError("route-frame-identities.csv must contain presentation identities after renders")
        if (_csv_int(row, "record_id", "route identity presentation record_id", 1) != presentation_id
                or _csv_int(row, "frame_id", "route identity presentation frame_id", 1) != frame_id):
            raise BundleError("route-frame-identities.csv presentation identity does not match presentations.csv")
        route_digest = _validate_sha(row.get("route_frame_id_sha256"),
                                     "route identity presentation route_frame_id_sha256")
        if route_digest != frame_digests.get(frame_id):
            raise BundleError("route-frame-identities.csv presentation route identity does not match its rendered frame")
    return frame_digests


def _resource_samples(root: Path, ledger: dict[str, Any] | None, rendered: dict[int, dict[str, Any]],
                      frame_digests: dict[int, str]) -> tuple[list[dict[str, str]], str | None]:
    name = "resource-binding.json"
    path = root / name
    if not path.exists() and not path.is_symlink():
        return _read_csv(root, "resource-samples.csv"), None
    if ledger is None:
        raise BundleError("resource-binding.json requires a frame ledger")
    binding = _read_json(_safe_file(root, name, name, MAX_JSON_BYTES))
    _require_keys(binding, {"schemaVersion", "inputSha256", "resourceSamplesSha256", "frames"}, name)
    if _required_int(binding["schemaVersion"], "resource binding version") != 1:
        raise BundleError("unsupported resource binding version")
    if binding["inputSha256"] != ledger["evidence"]["inputSha256"]:
        raise BundleError("resource binding does not match the frame ledger input")
    digest = _validate_sha(binding["resourceSamplesSha256"], "resourceSamplesSha256")
    links = binding["frames"]
    if not isinstance(links, list) or not 1 <= len(links) <= MEASURED_SECONDS + 1:
        raise BundleError("resource binding requires at most one frame per measured second")
    rows = _read_csv(root, "resource-samples.csv", expected_sha=digest)
    if len(rows) != len(links):
        raise BundleError("resource binding must cover every CSV row")
    # The sampler never skips an occupied second or backfills an idle one.
    first_frames: dict[int, int] = {}
    for frame_id, render in rendered.items():
        first_frames.setdefault(int(render["elapsedSeconds"]), frame_id)
    if len(links) != len(first_frames):
        raise BundleError("resource binding must cover every occupied request second")
    for row, link, expected_id in zip(rows, links, first_frames.values()):
        frame = _required_object(link, "resource frame")
        _require_keys(frame, {"frameId", "routeFrameIdSha256"}, "resource frame")
        frame_id = _required_int(frame["frameId"], "resource frameId", 1)
        if frame_id != expected_id:
            raise BundleError("resource frame must be the first submission of its second")
        if frame["routeFrameIdSha256"] != frame_digests[frame_id]:
            raise BundleError("resource frame does not match the route identity")
        start = rendered[frame_id]["elapsedSeconds"]
        # The request occurs inside CPU submission. Its full duration is a conservative upper bound.
        latest = math.nextafter(start + rendered[frame_id]["cpuMs"] / 1000, math.inf)
        gpu_completion = rendered[frame_id]["gpuCompletedAtRouteSeconds"]
        if gpu_completion is not None:
            latest = min(latest, gpu_completion)
        sampled = _csv_number(row, "elapsed_seconds", "resource elapsed_seconds")
        if not start <= sampled <= latest:
            raise BundleError("resource sample time does not match its submission")
    return rows, digest


def _validate_adaptive_visual_samples(run_root: Path, ledger: dict[str, Any],
                                      rendered: dict[int, dict[str, Any]],
                                      presented_rows: list[dict[str, str]],
                                      window: dict[str, Any]) -> list[dict[str, Any]]:
    if ledger["schemaVersion"] != ADAPTIVE_SCHEMA_VERSION:
        return []
    policy = ledger["capturePolicy"]
    evidence = ledger["evidence"]
    sample_rows = _read_csv(ledger["directory"], "visual-samples.csv",
                            expected_header=VISUAL_SAMPLE_CSV_HEADERS,
                            expected_sha=evidence["outputSha256"]["visualSamples"],
                            expected_binding="producer evidence.outputSha256.visualSamples")
    if len(sample_rows) != evidence["counts"]["visualSamples"]:
        raise BundleError("producer evidence visualSamples count does not match visual-samples.csv")
    if len(sample_rows) > policy["maximumVisualSamples"]:
        raise BundleError("visual-samples.csv exceeds the frozen sample count bound")

    callback_by_token: dict[str, tuple[int, float]] = {}
    render_token_to_frame: dict[str, int] = {}
    for frame_id, frame in rendered.items():
        token = _required_string(frame.get("presentationToken"), f"rendered frame {frame_id}.presentationToken", 128)
        if TOKEN.fullmatch(token) is None or token in render_token_to_frame:
            raise BundleError("adaptive rendered frames must use unique valid presentation tokens")
        render_token_to_frame[token] = frame_id
    for row in presented_rows:
        token = _required_string(row.get("presentation_token"), "presentation_token", 128)
        if TOKEN.fullmatch(token) is None or token in callback_by_token:
            raise BundleError("adaptive presentations must use unique valid presentation tokens")
        frame_id = _csv_int(row, "frame_id", "presented frame_id", 1)
        if token in render_token_to_frame and render_token_to_frame[token] != frame_id:
            raise BundleError("presentation render token is attached to a different frame")
        callback_by_token[token] = (frame_id,
                                    _csv_number(row, "presented_at_seconds", "presented_at_seconds", 0.000_000_001))

    identity_rows = _read_csv(ledger["directory"], "route-frame-identities.csv",
                              expected_sha=ledger["evidence"]["outputSha256"]["routeFrameIdentities"],
                              expected_binding="producer evidence.outputSha256.routeFrameIdentities")
    render_route_digests: dict[int, str] = {}
    for row in identity_rows:
        if row["record_type"] == "render":
            frame_id = _csv_int(row, "frame_id", "route identity frame_id", 1)
            render_route_digests[frame_id] = _validate_sha(row.get("route_frame_id_sha256"),
                                                            "route identity route_frame_id_sha256")

    sample_ids: set[str] = set()
    sample_frames: set[int] = set()
    sample_tiers: set[str] = set()
    visual_samples: list[dict[str, Any]] = []
    for index, row in enumerate(sample_rows):
        label = f"visual-samples.csv row {index + 2}"
        sample_id = _required_string(row.get("sample_id"), f"{label}.sample_id", 128)
        if TOKEN.fullmatch(sample_id) is None:
            raise BundleError(f"{label}.sample_id contains unsupported characters")
        capture_id = _required_string(row.get("capture_id"), f"{label}.capture_id", 36)
        if capture_id != ledger["captureId"]:
            raise BundleError(f"{label}.capture_id does not match the capture header")
        frame_id = _csv_int(row, "frame_id", f"{label}.frame_id", 1)
        frame = rendered.get(frame_id)
        if frame is None:
            raise BundleError(f"{label} refers to unknown rendered frame {frame_id}")
        route_digest = _validate_sha(row.get("route_frame_id_sha256"), f"{label}.route_frame_id_sha256")
        if route_digest != render_route_digests.get(frame_id):
            raise BundleError(f"{label} route identity does not match rendered frame {frame_id}")
        token = _required_string(row.get("presentation_token"), f"{label}.presentation_token", 128)
        callback = callback_by_token.get(token)
        if (token != frame["presentationToken"] or callback is None or callback[0] != frame_id):
            raise BundleError(f"{label} is not attached to the actual presentation of frame {frame_id}")
        sampled_at = _csv_number(row, "sampled_at_seconds", f"{label}.sampled_at_seconds", WINDOW_START)
        if sampled_at > window["endSeconds"] + policy["maximumVisualSampleDrainSeconds"]:
            raise BundleError(f"{label} exceeds the bounded post-capture sample drain")
        if sampled_at < max(callback[1], frame["elapsedSeconds"], frame["gpuCompletedAtRouteSeconds"]):
            raise BundleError(f"{label} predates frame presentation or GPU completion")
        tier_id = _required_string(row.get("internal_tier_id"), f"{label}.internal_tier_id", 64)
        if tier_id != frame["internalTierId"]:
            raise BundleError(f"{label}.internal_tier_id does not match rendered frame {frame_id}")
        internal_size = (_csv_int(row, "internal_width", f"{label}.internal_width", 1),
                         _csv_int(row, "internal_height", f"{label}.internal_height", 1))
        output_size = (_csv_int(row, "output_width", f"{label}.output_width", 1),
                       _csv_int(row, "output_height", f"{label}.output_height", 1))
        if internal_size != frame["dimensions"][:2] or output_size != frame["dimensions"][2:]:
            raise BundleError(f"{label} pixel sample extent does not match rendered frame {frame_id}")
        if (row.get("output_mode"), row.get("reconstruction_method")) != \
                (frame["outputMode"], frame["reconstructionMethod"]):
            raise BundleError(f"{label} output mode or reconstruction method does not match rendered frame {frame_id}")
        if sample_id in sample_ids or frame_id in sample_frames or tier_id in sample_tiers:
            raise BundleError("adaptive visual sample IDs, frame IDs, and tiers must each be unique")

        internal_path = f"pixels/visual-samples/{sample_id}.internal.png"
        output_path = f"pixels/visual-samples/{sample_id}.output.png"
        internal_file = _safe_file(run_root, internal_path, f"{label}.internalPNG", 64 * 1_048_576)
        output_file = _safe_file(run_root, output_path, f"{label}.outputPNG", 64 * 1_048_576)
        internal_width, internal_height, internal_sha = _png_pixels(internal_file)
        output_width, output_height, output_sha = _png_pixels(output_file)
        if (internal_width, internal_height) != internal_size or (output_width, output_height) != output_size:
            raise BundleError(f"{label} PNG dimensions do not match its frame sample")
        if internal_sha != _validate_sha(row.get("internal_pixel_sha256"), f"{label}.internal_pixel_sha256") \
                or output_sha != _validate_sha(row.get("output_pixel_sha256"), f"{label}.output_pixel_sha256"):
            raise BundleError(f"{label} PNG digests do not match the post-completion sample")
        visual_samples.append({
            "sampleId": sample_id, "frameId": frame_id, "internalTierId": tier_id,
            "sampledAtSeconds": sampled_at, "presentationToken": token,
            "internalPixelSha256": internal_sha, "outputPixelSha256": output_sha,
            "internalPNG": internal_path, "outputPNG": output_path,
            "internalPixels": {"width": internal_width, "height": internal_height},
            "outputPixels": {"width": output_width, "height": output_height},
        })
        sample_ids.add(sample_id)
        sample_frames.add(frame_id)
        sample_tiers.add(tier_id)

    used_tiers = {frame["internalTierId"] for frame in rendered.values()
                  if frame["presentationToken"] in callback_by_token}
    if used_tiers - sample_tiers:
        raise MissingEvidenceError("adaptive captures require one post-completion visual sample per presented internal tier")
    if sample_tiers - used_tiers:
        raise BundleError("visual sample refers to an internal tier with no presented fresh frame")
    return sorted(visual_samples, key=lambda item: item["frameId"])


def _rank(values: list[float], percentile: int) -> float:
    ordered = sorted(values)
    index = (len(ordered) * percentile + 99) // 100 - 1
    return ordered[index]


def _distribution(values: list[float]) -> dict[str, float]:
    return {"p50": _rank(values, 50), "p95": _rank(values, 95),
            "p99": _rank(values, 99), "max": max(values)}


def _png_pixels(path: Path) -> tuple[int, int, str]:
    raw = _read_bounded(path, 64 * 1_048_576)
    if not raw.startswith(b"\x89PNG\r\n\x1a\n"):
        raise BundleError(f"{path.name} is not a PNG")

    offset = 8
    width = height = 0
    saw_header = saw_data = saw_end = False
    data_closed = False
    compressed = bytearray()
    while offset < len(raw):
        if len(raw) - offset < 12:
            raise BundleError(f"{path.name} has a truncated PNG chunk")
        length = int.from_bytes(raw[offset:offset + 4], "big")
        kind = raw[offset + 4:offset + 8]
        end = offset + 12 + length
        if end > len(raw):
            raise BundleError(f"{path.name} has a truncated PNG chunk")
        data = raw[offset + 8:offset + 8 + length]
        stored_crc = int.from_bytes(raw[offset + 8 + length:end], "big")
        if zlib.crc32(kind + data) & 0xFFFFFFFF != stored_crc:
            raise BundleError(f"{path.name} has a PNG chunk checksum mismatch")
        if not saw_header:
            if kind != b"IHDR" or length != 13:
                raise BundleError(f"{path.name} must begin with one 13-byte IHDR")
            width = int.from_bytes(data[0:4], "big")
            height = int.from_bytes(data[4:8], "big")
            if width <= 0 or height <= 0 or data[8:13] != bytes((8, 6, 0, 0, 0)):
                raise BundleError(f"{path.name} must be non-interlaced 8-bit RGBA PNG")
            if (width * 4 + 1) * height > MAX_DECODED_PNG_BYTES:
                raise BundleError(f"{path.name} exceeds the decoded pixel budget")
            saw_header = True
        elif kind == b"IHDR":
            raise BundleError(f"{path.name} contains more than one IHDR")
        elif kind == b"PLTE":
            if saw_data or length == 0 or length > 768 or length % 3 != 0:
                raise BundleError(f"{path.name} has an invalid suggested PNG palette")
        elif kind == b"IDAT":
            if data_closed or saw_end:
                raise BundleError(f"{path.name} has non-contiguous PNG image data")
            if len(compressed) + length > 64 * 1_048_576:
                raise BundleError(f"{path.name} compressed image data exceeds 64 MiB")
            compressed.extend(data)
            saw_data = True
        elif kind == b"IEND":
            if length != 0 or not saw_data or saw_end:
                raise BundleError(f"{path.name} has an invalid IEND chunk")
            saw_end = True
            offset = end
            if offset != len(raw):
                raise BundleError(f"{path.name} contains bytes after IEND")
            break
        else:
            if saw_data:
                data_closed = True
            # RGBA pixel evidence only needs IHDR, IDAT, IEND, and optional ancillary chunks.
            if kind[0] & 0x20 == 0:
                raise BundleError(f"{path.name} contains an unsupported critical PNG chunk")
        offset = end
    if not saw_header or not saw_data or not saw_end:
        raise BundleError(f"{path.name} is missing required PNG image data")

    row_bytes = width * 4
    expected_bytes = (row_bytes + 1) * height
    try:
        decoder = zlib.decompressobj()
        decoded = decoder.decompress(compressed, expected_bytes + 1)
        if len(decoded) > expected_bytes or decoder.unconsumed_tail:
            raise BundleError(f"{path.name} expands beyond its declared pixel dimensions")
        decoded += decoder.flush(expected_bytes - len(decoded) + 1)
    except zlib.error as error:
        raise BundleError(f"{path.name} has invalid compressed image data") from error
    if len(decoded) != expected_bytes or not decoder.eof or decoder.unused_data or decoder.unconsumed_tail:
        raise BundleError(f"{path.name} image data does not match its declared dimensions")

    pixel_digest = hashlib.sha256()
    previous = bytearray(row_bytes)
    cursor = 0
    for _ in range(height):
        filter_type = decoded[cursor]
        cursor += 1
        if filter_type > 4:
            raise BundleError(f"{path.name} uses an invalid PNG row filter")
        encoded_row = decoded[cursor:cursor + row_bytes]
        cursor += row_bytes
        if filter_type == 0:
            pixel_digest.update(encoded_row)
            previous = bytearray(encoded_row)
            continue
        row = bytearray(encoded_row)
        for index in range(row_bytes):
            left = row[index - 4] if index >= 4 else 0
            above = previous[index]
            upper_left = previous[index - 4] if index >= 4 else 0
            if filter_type == 1:
                predictor = left
            elif filter_type == 2:
                predictor = above
            elif filter_type == 3:
                predictor = (left + above) // 2
            elif filter_type == 4:
                base = left + above - upper_left
                left_distance = abs(base - left)
                above_distance = abs(base - above)
                upper_left_distance = abs(base - upper_left)
                predictor = left if left_distance <= above_distance and left_distance <= upper_left_distance \
                    else (above if above_distance <= upper_left_distance else upper_left)
            else:
                predictor = 0
            row[index] = (row[index] + predictor) & 0xFF
        pixel_digest.update(row)
        previous = row
    return width, height, pixel_digest.hexdigest()


def _validate_route(route: dict[str, Any], route_info: dict[str, Any], total_seconds: int) -> str:
    _require_keys(route, {"schemaVersion", "routeId", "inputSource", "durationSeconds", "events"}, "route trace")
    if type(route.get("schemaVersion")) is not int or route["schemaVersion"] != SCHEMA_VERSION:
        raise BundleError("route schemaVersion must be 1")
    route_id = _required_string(route.get("routeId"), "route.routeId", 128)
    duration = _required_number(route.get("durationSeconds"), "route.durationSeconds", total_seconds)
    if duration != total_seconds:
        raise BundleError("route duration must equal warmup plus measured duration")
    if route.get("inputSource") != "fixed-time-trace":
        raise BundleError("route.inputSource must be fixed-time-trace")
    events = route.get("events")
    if not isinstance(events, list) or len(events) < 2 or len(events) > 10_000:
        raise BundleError("route.events must contain 2..10000 deterministic input events")
    previous = -1.0
    for index, event in enumerate(events):
        event = _required_object(event, f"route.events[{index}]")
        _require_keys(event, {"atSeconds", "buttons"}, f"route.events[{index}]")
        at = _required_number(event.get("atSeconds"), f"route.events[{index}].atSeconds")
        if at <= previous or at > duration:
            raise BundleError("route event times must increase and remain within the route")
        previous = at
        buttons = event.get("buttons")
        if not isinstance(buttons, list) or len(buttons) > 16:
            raise BundleError(f"route.events[{index}].buttons must be an array of at most 16 names")
        normalized = [_required_string(button, "route button", 32) for button in buttons]
        if normalized != sorted(set(normalized)):
            raise BundleError("route buttons must be unique and sorted for deterministic serialization")
    if events[0].get("atSeconds") != 0 or previous != duration:
        raise BundleError("route trace must begin at 0 and end at its declared duration")
    if route_info.get("routeId") != route_id:
        raise BundleError("route.routeId must match run.json")
    return route_id


def _validate_hardware(hardware: dict[str, Any], profile_name: str, output_width: int,
                       output_height: int, target_fps: int, capture_display_id: int | None) -> dict[str, Any]:
    """Validate reported capabilities. Only a captured run can bind the window to a display."""
    current_device = profile_name == "current_device"
    profile = None if current_device else PROFILES[profile_name]
    if type(hardware.get("schemaVersion")) is not int or hardware["schemaVersion"] not in {1, 2}:
        raise BundleError("NativeHardwareReport schemaVersion must be 1 or 2")
    macos_version = _required_string(hardware.get("macOSVersion"), "hardware.macOSVersion", 64)
    hardware_cpu_count = _required_int(hardware.get("activeLogicalCPUCount"), "hardware.activeLogicalCPUCount", 1)
    memory_bytes = _required_int(hardware.get("physicalMemoryBytes"), "hardware.physicalMemoryBytes", 1)
    gib = 1024 ** 3
    if not current_device and (memory_bytes + gib // 2) // gib != profile["memory_gib"]:
        raise BundleError(f"{profile_name} requires {profile['memory_gib']} GiB unified memory")
    hardware_thermal = _required_string(hardware.get("thermalState"), "hardware.thermalState", 32)
    if hardware_thermal not in THERMAL_STATES:
        raise BundleError("hardware.thermalState must be nominal, fair, serious, or critical")
    gpu_value = hardware.get("gpu")
    display_value = hardware.get("display")
    unavailable = []
    if gpu_value is None:
        unavailable.append("hardware.gpu is unavailable; collect --hardware-report on the target Mac "
                           "with Metal device access")
    if display_value is None:
        unavailable.append("hardware.display is unavailable; collect --hardware-report in the target "
                           "display's active macOS session")
    if unavailable:
        raise MissingEvidenceError("; ".join(unavailable))
    gpu = _required_object(gpu_value, "hardware.gpu")
    gpu_name = _required_string(gpu.get("name"), "hardware.gpu.name", 256)
    if not current_device and profile["gpu_pattern"].search(gpu_name) is None:
        raise BundleError(f"hardware GPU {gpu_name!r} does not match {profile_name}")
    maximum_buffer_bytes = _required_int(gpu.get("maximumBufferBytes"), "hardware.gpu.maximumBufferBytes", 1)
    working_set_bytes = _required_int(gpu.get("recommendedWorkingSetBytes"), "hardware.gpu.recommendedWorkingSetBytes", 1)
    if gpu.get("unifiedMemory") is not True:
        raise BundleError("hardware.gpu.unifiedMemory must be true")
    display = _required_object(display_value, "hardware.display")
    mode_width = _required_int(display.get("modeWidthPixels"), "hardware.display.modeWidthPixels", 1)
    mode_height = _required_int(display.get("modeHeightPixels"), "hardware.display.modeHeightPixels", 1)
    hardware_display_id = _required_int(display.get("displayID"), "hardware.display.displayID", 1)
    if capture_display_id is not None and hardware_display_id != capture_display_id:
        raise BundleError("capture.displayID must match the display in hardware-report.json")
    refresh = _required_int(display.get("advertisedMaximumFPS"), "hardware.display.advertisedMaximumFPS", 1)
    mode_refresh = _required_number(display.get("modeRefreshHz"), "hardware.display.modeRefreshHz", 1)
    if mode_width < output_width or mode_height < output_height or refresh < target_fps:
        raise BundleError("hardware display mode must support the requested output size and target cadence "
                          f"(reported {mode_width}x{mode_height}, advertised maximum {refresh} FPS, "
                          f"required at least {output_width}x{output_height} at {target_fps} FPS)")
    if mode_refresh < target_fps:
        raise BundleError("active display mode refresh must support the requested target cadence "
                          f"(reported {mode_refresh} Hz, required at least {target_fps} Hz)")
    return {
        "displayID": hardware_display_id,
        "gpu": gpu_name,
        "gpuCapabilities": {"maximumBufferBytes": maximum_buffer_bytes,
                            "recommendedWorkingSetBytes": working_set_bytes},
        "memoryBytes": memory_bytes,
        "activeLogicalCPUCount": hardware_cpu_count,
        "macOSVersion": macos_version,
        "displayMode": {"widthPixels": mode_width, "heightPixels": mode_height,
                        "refreshHz": mode_refresh, "advertisedMaximumFPS": refresh},
    }


def _current_device_target(width: int, height: int, fps: int) -> None:
    if fps not in {30, 60, 120}:
        raise BundleError("current_device targetFPS must be 30, 60, or 120")
    if not (1 <= width <= 3840 and 1 <= height <= 2160):
        raise BundleError("current_device output must fit within 3840x2160")


def _preflight_hardware(path: Path, target: tuple[int, int, int] | None = None) -> dict[str, Any]:
    if path.is_symlink() or not path.is_file():
        raise BundleError("hardware report must be a regular file, not a symlink")
    if target is None:
        profile_name = "m1_max_32gb"
        width, height = FIXED_OUTPUT_PIXELS
        fps = PROFILES[profile_name]["target_fps"]
    else:
        profile_name = "current_device"
        width, height, fps = target
        _current_device_target(width, height, fps)
    hardware = _validate_hardware(_read_json(path), profile_name, width, height, fps, None)
    return {
        "evidenceScope": "hardware_preflight_only",
        "hostProfile": profile_name,
        "status": "eligible",
        "target": {"outputMode": "native", "targetFPS": fps,
                   "outputPixels": {"width": width, "height": height}},
        "performanceTargets": {"status": "unverified", "reason": "No frames or presentations were measured."},
        **hardware,
    }


CAPTURE_COUNT_KEYS = {"acceptedSubmissions", "callbacksReceived", "callbacksMissing", "invalidTimestamps",
                      "invalidPairs", "segmentBreaks", "excludedSubmissions", "presentationIntervals",
                      "renderedFrames", "offscreenSamples"}


def _fixed_pixel_evidence(options: dict[str, Any], frame_digests: dict[int, str],
                          target_fps: int, presentations: list[int]) -> dict[str, Any]:
    """Match the direct SDR recorder's one fresh submission per scripted tick."""
    count = MEASURED_SECONDS * target_fps
    if len(frame_digests) != count or len(presentations) != count:
        raise BundleError("fixed replay requires one measured submission and presentation per tick")
    warmup = WARMUP_SECONDS * target_fps
    for ordinal, presented in enumerate(presentations, 1):
        expected = hashlib.sha256(f"route-{warmup + ordinal}".encode()).hexdigest()
        if presented != ordinal or frame_digests.get(ordinal) != expected:
            raise BundleError(f"fixed replay frame {ordinal} does not match its scheduled route step")
    frame = _required_int(options.get("sampleFrameID"), "qualityOptions.sampleFrameID", 1)
    step = _required_int(options.get("sampleRouteFrameID"), "qualityOptions.sampleRouteFrameID", 1)
    if frame > count or step != warmup + frame:
        raise BundleError("fixed replay sample does not match the selected route step")
    stem = f"pixels/visual-samples/fixed-{frame}"
    return {"frameId": frame, "internalPNG": f"{stem}.internal.png", "outputPNG": f"{stem}.output.png"}


def _validate_run(run_root: Path, expected_name: str, *, draft: dict[str, Any] | None = None,
                  prepare_current_device: bool = False) -> dict[str, Any]:
    preparing = draft is not None
    manifest = draft if preparing else _read_json(_safe_file(run_root, "run.json", "run.json", MAX_JSON_BYTES))
    manifest_keys = {"schemaVersion", "runId", "runIndex", "capturedAtUTC", "hostProfile", "machine",
                     "capture", "captureWindow", "captureEvidence", "workload", "source", "route",
                     "hardwareReportPath", "pixelEvidence"}
    if preparing or "frameLedgerPath" in manifest:
        manifest_keys.add("frameLedgerPath")
    if preparing:
        manifest_keys -= {"captureEvidence", "pixelEvidence"}
    _require_keys(manifest, manifest_keys, "run-input.json" if preparing else "run.json")
    if type(manifest.get("schemaVersion")) is not int or manifest["schemaVersion"] != SCHEMA_VERSION:
        raise BundleError("run.json schemaVersion must be 1")
    run_id = _required_string(manifest.get("runId"), "runId", 128)
    run_index = _required_int(manifest.get("runIndex"), "runIndex", 1)
    if run_index != RUN_NAMES.index(expected_name) + 1:
        raise BundleError(f"{expected_name} runIndex must be {RUN_NAMES.index(expected_name) + 1}")
    captured_at = manifest.get("capturedAtUTC")
    _parse_route_start_utc(captured_at)

    profile_name = _required_string(manifest.get("hostProfile"), "hostProfile", 64)
    profile = PROFILES.get(profile_name)
    current_device = profile_name == "current_device"
    if profile is None and not current_device:
        raise BundleError("hostProfile must be m1_max_32gb, base_m1_8gb, or current_device")
    machine = _required_object(manifest.get("machine"), "machine")
    _require_keys(machine, {"modelIdentifier"}, "machine")
    model = _required_string(machine.get("modelIdentifier"), "machine.modelIdentifier", 128)
    if current_device and model.strip().casefold().startswith(("virtualmac", "synthetic")):
        raise BundleError("current_device requires a physical machine model")
    capture = _required_object(manifest.get("capture"), "capture")
    _require_keys(capture, {"warmupSeconds", "measuredSeconds", "targetFPS", "outputMode", "internalWidth",
                            "internalHeight", "outputWidth", "outputHeight", "reconstructionMethod", "displayID"},
                  "capture")
    capture_display_id = _required_int(capture.get("displayID"), "capture.displayID", 1)
    if _required_int(capture.get("warmupSeconds"), "capture.warmupSeconds", 1) != WARMUP_SECONDS:
        raise BundleError(f"capture.warmupSeconds must be {WARMUP_SECONDS}")
    if _required_int(capture.get("measuredSeconds"), "capture.measuredSeconds", 1) != MEASURED_SECONDS:
        raise BundleError(f"capture.measuredSeconds must be {MEASURED_SECONDS}")
    target_fps = _required_int(capture.get("targetFPS"), "capture.targetFPS", 1)
    if not current_device and target_fps != profile["target_fps"]:
        raise BundleError(f"{profile_name} targetFPS must be {profile['target_fps']}")
    output_mode = _required_string(capture.get("outputMode"), "capture.outputMode", 32)
    adaptive_candidate = profile_name == "m1_max_32gb" and output_mode == "reconstructed"
    if current_device and output_mode != "native":
        raise BundleError("current_device requires native output")
    if not current_device and output_mode != profile["output_mode"] and not adaptive_candidate:
        raise BundleError(f"{profile_name} outputMode must be {profile['output_mode']}")
    internal_width = _required_int(capture.get("internalWidth"), "capture.internalWidth", 1)
    internal_height = _required_int(capture.get("internalHeight"), "capture.internalHeight", 1)
    output_width = _required_int(capture.get("outputWidth"), "capture.outputWidth", 1)
    output_height = _required_int(capture.get("outputHeight"), "capture.outputHeight", 1)
    if current_device:
        _current_device_target(output_width, output_height, target_fps)
    if not current_device and (output_width, output_height) != FIXED_OUTPUT_PIXELS:
        raise BundleError("capture output must be 3840x2160")
    reconstruction_method = capture.get("reconstructionMethod")
    adaptive_initial_tier = (internal_width, internal_height) in {
        (tier["width"], tier["height"]) for tier in ADAPTIVE_INTERNAL_TIERS
    }
    if adaptive_candidate and not adaptive_initial_tier:
        raise BundleError("adaptive M1 Max capture must start in a declared internal tier")
    if output_mode == "native":
        if (internal_width, internal_height) != (output_width, output_height) or reconstruction_method is not None:
            if current_device:
                raise BundleError("native capture must use matching internal and output pixels with no reconstruction method")
            raise BundleError("native 4K capture must render 3840x2160 internally with no reconstruction method")
    else:
        _required_string(reconstruction_method, "capture.reconstructionMethod", 128)
        if internal_width >= output_width or internal_height >= output_height:
            raise BundleError("reconstructed 4K capture must use a smaller internal resolution")

    window = _required_object(manifest.get("captureWindow"), "captureWindow")
    _require_keys(window, {"clock", "startSeconds", "endSeconds"}, "captureWindow")
    if window.get("clock") != "host-monotonic-seconds-from-route-start":
        raise BundleError("captureWindow.clock must use the declared host monotonic route clock")
    window_start = _required_number(window.get("startSeconds"), "captureWindow.startSeconds")
    window_end = _required_number(window.get("endSeconds"), "captureWindow.endSeconds")
    if window_start != WARMUP_SECONDS or window_end - window_start != MEASURED_SECONDS:
        raise BundleError("captureWindow must cover exactly the measured portion after the 60-second warm-up")

    workload = _required_object(manifest.get("workload"), "workload")
    _require_keys(workload, {"sceneId", "settingsPath", "settingsSha256"}, "workload")
    workload_id = _required_string(workload.get("sceneId"), "workload.sceneId", 128)
    settings_sha = _validate_sha(workload.get("settingsSha256"), "workload.settingsSha256")
    settings_path = _safe_file(run_root, workload.get("settingsPath"), "workload.settingsPath", MAX_JSON_BYTES)
    settings_raw = _read_bounded(settings_path, MAX_JSON_BYTES)
    settings_document = _parse_json(settings_path, settings_raw)
    required_settings = {"contentVersion", "renderMode", "targetFPS", "internalWidth", "internalHeight",
                         "outputWidth", "outputHeight", "qualityOptions", "reconstructionSettings"}
    missing_settings = sorted(required_settings - set(settings_document))
    if missing_settings:
        raise BundleError("workload settings missing required fields: " + ", ".join(missing_settings))
    _required_string(settings_document.get("contentVersion"), "workload settings.contentVersion", 128)
    if settings_document.get("renderMode") != output_mode:
        raise BundleError("workload settings.renderMode does not match capture.outputMode")
    settings_dimensions = tuple(_required_int(settings_document.get(key), f"workload settings.{key}", 1)
                                for key in ("internalWidth", "internalHeight", "outputWidth", "outputHeight"))
    if settings_dimensions != (internal_width, internal_height, output_width, output_height):
        raise BundleError("workload settings dimensions do not match run.json")
    if _required_int(settings_document.get("targetFPS"), "workload settings.targetFPS", 1) != target_fps:
        raise BundleError("workload settings.targetFPS does not match capture.targetFPS")
    quality_options = _required_object(settings_document.get("qualityOptions"), "workload settings.qualityOptions")
    if not quality_options:
        raise BundleError("workload settings.qualityOptions must record at least one explicit option")
    reconstruction_settings = settings_document.get("reconstructionSettings")
    if output_mode == "native":
        if reconstruction_settings is not None:
            raise BundleError("native workload settings must set reconstructionSettings to null")
    else:
        reconstruction_settings = _required_object(reconstruction_settings,
                                                   "workload settings.reconstructionSettings")
        if not reconstruction_settings:
            raise BundleError("reconstructed workload settings must record reconstructionSettings")
        if reconstruction_settings.get("method") != reconstruction_method:
            raise BundleError("workload settings reconstruction method does not match capture.reconstructionMethod")
    canonical_settings = json.dumps(settings_document, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
    if settings_raw != canonical_settings:
        raise BundleError("workload settings file must use canonical compact JSON")
    if hashlib.sha256(settings_raw).hexdigest() != settings_sha:
        raise BundleError("workload settings SHA-256 does not match run.json")

    source = _required_object(manifest.get("source"), "source")
    _require_keys(source, {"commit", "buildId", "binarySha256", "dirtyTree", "toolchain"}, "source")
    commit = _required_string(source.get("commit"), "source.commit", 40)
    if not COMMIT.fullmatch(commit):
        raise BundleError("source.commit must be a full lowercase 40-character Git commit")
    build_id = _required_string(source.get("buildId"), "source.buildId", 256)
    binary_sha = _validate_sha(source.get("binarySha256"), "source.binarySha256")
    if source.get("dirtyTree") is not False:
        raise BundleError("source.dirtyTree must be false for a qualifying capture")
    toolchain = _required_string(source.get("toolchain"), "source.toolchain", 256)

    hardware_path = _safe_file(run_root, manifest.get("hardwareReportPath"), "hardwareReportPath", MAX_JSON_BYTES)
    hardware_raw = _read_bounded(hardware_path, MAX_JSON_BYTES)
    hardware = _validate_hardware(_parse_json(hardware_path, hardware_raw), profile_name, output_width,
                                  output_height, target_fps, capture_display_id)

    route_meta = _required_object(manifest.get("route"), "route")
    _require_keys(route_meta, {"routeId", "tracePath", "sha256"}, "route")
    route_path = _safe_file(run_root, route_meta.get("tracePath"), "route.tracePath", MAX_JSON_BYTES)
    route_sha = _validate_sha(route_meta.get("sha256"), "route.sha256")
    route_raw = _read_bounded(route_path, MAX_JSON_BYTES)
    if hashlib.sha256(route_raw).hexdigest() != route_sha:
        raise BundleError("route trace SHA-256 does not match run.json")
    route = _parse_json(route_path, route_raw)
    route_id = _validate_route(route, route_meta, WARMUP_SECONDS + MEASURED_SECONDS)

    frame_ledger = None
    frame_data_root = run_root
    if "frameLedgerPath" in manifest:
        frame_ledger = _read_frame_ledger(
            run_root, manifest["frameLedgerPath"], manifest, capture, window,
            {"commit": commit, "buildId": build_id, "binarySha256": binary_sha, "toolchain": toolchain},
            settings_sha, hashlib.sha256(hardware_raw).hexdigest(), route_sha)
        frame_data_root = frame_ledger["directory"]
    if current_device and (frame_ledger is None or frame_ledger["schemaVersion"] != SCHEMA_VERSION
                           or frame_ledger["evidence"]["evidenceScope"] != "physical"):
        raise BundleError("current_device requires a physical v1 frame ledger")
    if build_id == "streamed-sector-native-sdr-readback-v2":
        if not current_device:
            raise BundleError("streamed replay requires current_device evidence")
        start = _read_json(_safe_file(run_root, "route-start.json", "route-start.json", 1024))
        _require_keys(start, {"schemaVersion", "inputSha256", "capturedAtUTC"}, "route-start.json")
        if _required_int(start["schemaVersion"], "route-start.json schemaVersion", 1) != 1:
            raise BundleError("unsupported route-start.json schemaVersion")
        if start["inputSha256"] != frame_ledger["evidence"]["inputSha256"]:
            raise BundleError("route-start.json does not match the frame ledger input")
        if _parse_route_start_utc(start["capturedAtUTC"], "route-start.json capturedAtUTC") != _parse_route_start_utc(captured_at):
            raise BundleError("capturedAtUTC does not match route-start.json")
    adaptive_capture = frame_ledger is not None and frame_ledger["schemaVersion"] == ADAPTIVE_SCHEMA_VERSION
    if preparing:
        if prepare_current_device:
            if not current_device:
                raise BundleError("current-device preparation requires a physical current_device v1 ledger")
        elif not adaptive_capture:
            raise BundleError("manifest preparation requires a v2 adaptive frame ledger")
        events = _safe_file(run_root, "capture-events.jsonl", "capture-events.jsonl", 64 * 1024 * 1024)
        if _sha256(events, 64 * 1024 * 1024) != frame_ledger["evidence"]["inputSha256"]:
            raise BundleError("capture-events.jsonl does not match the frame ledger input")
        counts = frame_ledger["evidence"]["counts"]
        manifest["captureEvidence"] = {
            key: counts["presentations"] - 1 if key == "presentationIntervals" else counts[key]
            for key in CAPTURE_COUNT_KEYS
        }
    evidence = _required_object(manifest.get("captureEvidence"), "captureEvidence")
    _require_keys(evidence, CAPTURE_COUNT_KEYS, "captureEvidence")
    evidence_counts = {key: _required_int(evidence.get(key), f"captureEvidence.{key}") for key in CAPTURE_COUNT_KEYS}
    if evidence_counts["acceptedSubmissions"] <= 0:
        raise BundleError("captureEvidence.acceptedSubmissions must be greater than zero")
    if evidence_counts["callbacksReceived"] + evidence_counts["callbacksMissing"] != evidence_counts["acceptedSubmissions"]:
        raise BundleError("capture callback counts must reconcile with accepted submissions")
    if evidence_counts["callbacksMissing"] != 0:
        raise MissingEvidenceError("captureEvidence.callbacksMissing must be zero for complete presentation evidence")
    for key in ("invalidTimestamps", "invalidPairs", "segmentBreaks", "excludedSubmissions"):
        if evidence_counts[key] != 0:
            raise BundleError(f"captureEvidence.{key} must be zero for a complete evidence bundle")

    adaptive_policy = frame_ledger["capturePolicy"] if adaptive_capture else None
    adaptive_tiers = {tier["id"]: tier for tier in adaptive_policy["internalTiers"]} if adaptive_policy else {}
    rendered_rows = _read_csv(
        frame_data_root, "rendered-frames.csv",
        expected_sha=frame_ledger["evidence"]["outputSha256"]["renderedFrames"] if frame_ledger else None,
        expected_binding="producer evidence.outputSha256.renderedFrames",
        expected_header=ADAPTIVE_CSV_HEADERS["rendered-frames.csv"] if adaptive_capture else None,
        allowed_empty_fields=(
            {"internal_pixel_sha256", "output_pixel_sha256", "transition_reason"}
            if adaptive_capture else None
        ),
    )
    rendered: dict[int, dict[str, Any]] = {}
    cpu_ms: list[float] = []
    gpu_ms: list[float] = []
    rendered_times: list[float] = []
    dimensions: tuple[int, int, int, int] | None = None
    previous_tier: dict[str, Any] | None = None
    last_transition_elapsed: float | None = None
    transition_count = 0
    for row in rendered_rows:
        frame_id = _csv_int(row, "frame_id", "rendered frame_id", 1)
        if frame_id in rendered:
            raise BundleError(f"rendered-frames.csv repeats frame_id {frame_id}")
        elapsed = _csv_number(row, "elapsed_seconds", "rendered elapsed_seconds")
        if not window_start <= elapsed <= window_end or rendered_times and elapsed <= rendered_times[-1]:
            raise BundleError("rendered frame timestamps must increase inside the measured capture window")
        rendered_times.append(elapsed)
        cpu = _csv_number(row, "cpu_ms", "rendered cpu_ms")
        gpu_time = _csv_number(row, "gpu_ms", "rendered gpu_ms")
        widths = (_csv_int(row, "internal_width", "internal_width", 1),
                  _csv_int(row, "internal_height", "internal_height", 1),
                  _csv_int(row, "output_width", "output_width", 1),
                  _csv_int(row, "output_height", "output_height", 1))
        if adaptive_capture:
            presentation_token = _required_string(row.get("presentation_token"),
                                                  "rendered presentation_token", 128)
            if TOKEN.fullmatch(presentation_token) is None:
                raise BundleError("rendered presentation_token contains unsupported characters")
            gpu_completed_at = _csv_number(row, "gpu_completed_at_route_seconds",
                                           "gpu_completed_at_route_seconds", WINDOW_START)
            if gpu_completed_at > window_end + adaptive_policy["maximumVisualSampleDrainSeconds"]:
                raise BundleError("GPU completion route time exceeds the bounded visual-sample drain")
            if gpu_completed_at < elapsed:
                raise BundleError(f"rendered frame {frame_id} GPU completion predates frame submission")
            tier_id = _required_string(row.get("internal_tier_id"), "rendered internal_tier_id", 64)
            tier = adaptive_tiers.get(tier_id)
            if tier is None:
                raise BundleError(f"rendered frame {frame_id} uses an undeclared internal tier")
            if widths[:2] != (tier["width"], tier["height"]):
                raise BundleError(f"rendered frame {frame_id} internal dimensions do not match its declared tier")
            if widths[2:] != (output_width, output_height):
                raise BundleError("adaptive rendered frame changed the fixed 3840x2160 output extent")
            if (row.get("output_mode"), row.get("reconstruction_method")) != (output_mode, reconstruction_method):
                raise BundleError("adaptive rendered frame changed output mode or reconstruction method")
            reason = row.get("transition_reason") or None
            if reason is not None and reason not in ADAPTIVE_TRANSITION_REASONS:
                raise BundleError(f"rendered frame {frame_id} has an unsupported tier transition reason")
            if previous_tier is None:
                if reason != "initial":
                    raise BundleError("the first adaptive rendered frame must declare transition_reason initial")
                last_transition_elapsed = elapsed
            elif tier["id"] == previous_tier["id"]:
                if reason is not None:
                    raise BundleError("transition_reason must be empty when the tier does not change")
            else:
                expected_reason = "reduceInternalResolution" if tier["qualityRank"] < previous_tier["qualityRank"] \
                    else "restoreInternalResolution"
                if reason != expected_reason:
                    raise BundleError("adaptive tier transition direction does not match quality rank")
                if last_transition_elapsed is None or elapsed - last_transition_elapsed < \
                        adaptive_policy["minimumTierDwellSeconds"]:
                    raise BundleError("adaptive tier changes violate the minimum dwell interval")
                transition_count += 1
                if transition_count > adaptive_policy["maximumTierTransitions"]:
                    raise BundleError("adaptive tier changes exceed the frozen transition limit")
                last_transition_elapsed = elapsed
            previous_tier = tier
            if row.get("internal_pixel_sha256") or row.get("output_pixel_sha256"):
                raise BundleError("adaptive rendered rows must keep pixel hashes in separate visual-sample events")
            internal_sha = output_sha = None
            if frame_id == 1 and widths[:2] != (internal_width, internal_height):
                raise BundleError("run.json capture internal dimensions must match the first adaptive frame")
        else:
            if widths != (internal_width, internal_height, output_width, output_height):
                raise BundleError("rendered frame dimensions do not match run.json")
            if dimensions is not None and dimensions != widths:
                raise BundleError("rendered frame dimensions changed during the measured capture")
            internal_sha = _validate_sha(row.get("internal_pixel_sha256"), "rendered internal_pixel_sha256")
            output_sha = _validate_sha(row.get("output_pixel_sha256"), "rendered output_pixel_sha256")
            if prepare_current_device and internal_sha != output_sha:
                raise BundleError(f"fixed direct SDR frame {frame_id} must use the same surface for both images")
        dimensions = widths
        rendered[frame_id] = {"elapsedSeconds": elapsed, "cpuMs": cpu, "gpuMs": gpu_time,
                              "internalPixelSha256": internal_sha, "outputPixelSha256": output_sha,
                              "internalTierId": row.get("internal_tier_id") if adaptive_capture else None,
                              "transitionReason": reason if adaptive_capture else None,
                              "outputMode": row.get("output_mode") if adaptive_capture else output_mode,
                              "reconstructionMethod": row.get("reconstruction_method")
                                  if adaptive_capture else reconstruction_method,
                              "presentationToken": row.get("presentation_token") if adaptive_capture else None,
                              "gpuCompletedAtRouteSeconds": gpu_completed_at if adaptive_capture else None,
                              "dimensions": widths}
        cpu_ms.append(cpu)
        gpu_ms.append(gpu_time)
    if sorted(rendered) != list(range(1, len(rendered) + 1)):
        raise BundleError("rendered frame IDs must be contiguous from 1")
    if len(rendered) != evidence_counts["renderedFrames"]:
        raise BundleError("captureEvidence.renderedFrames does not match rendered-frames.csv")
    if rendered_times[0] > window_start + 1 or rendered_times[-1] < window_end - 1:
        raise MissingEvidenceError("rendered frame stream does not cover the measured capture window")

    presented_rows = _read_csv(
        frame_data_root, "presentations.csv",
        expected_sha=frame_ledger["evidence"]["outputSha256"]["presentations"] if frame_ledger else None,
        expected_binding="producer evidence.outputSha256.presentations",
        expected_header=ADAPTIVE_PRESENTATION_CSV_HEADERS if adaptive_capture else None,
    )
    presentation_times: list[float] = []
    presentation_ids: list[int] = []
    presented_frame_ids: list[int] = []
    previous_time = -1.0
    for row in presented_rows:
        presentation_id = _csv_int(row, "presentation_id", "presentation_id", 1)
        frame_id = _csv_int(row, "frame_id", "presented frame_id", 1)
        timestamp = _csv_number(row, "presented_at_seconds", "presented_at_seconds", 0.000_000_001)
        if not window_start <= timestamp <= window_end:
            raise BundleError("presentation timestamp is outside the measured capture window")
        if frame_id not in rendered:
            raise BundleError(f"presentations.csv refers to unknown rendered frame {frame_id}")
        if timestamp < rendered[frame_id]["elapsedSeconds"]:
            raise BundleError("presentation timestamp must not precede its rendered frame timestamp")
        if timestamp <= previous_time:
            raise BundleError("presentation timestamps must increase strictly")
        previous_time = timestamp
        presentation_ids.append(presentation_id)
        presented_frame_ids.append(frame_id)
        presentation_times.append(timestamp)
    if presentation_ids != list(range(1, len(presentation_ids) + 1)):
        raise BundleError("presentation IDs must be contiguous from 1")
    if len(presentation_times) < 2:
        raise MissingEvidenceError("at least two actual presentation timestamps are required")
    if len(presented_rows) != evidence_counts["callbacksReceived"]:
        raise BundleError("captureEvidence.callbacksReceived does not match presentations.csv")
    presentation_intervals_ms = [(right - left) * 1000 for left, right in zip(presentation_times, presentation_times[1:])]
    if len(presentation_intervals_ms) != evidence_counts["presentationIntervals"]:
        raise BundleError("captureEvidence.presentationIntervals does not match presentations.csv")
    if presentation_times[0] > window_start + 1 or presentation_times[-1] < window_end - 1:
        raise MissingEvidenceError("presentation timestamps do not cover the measured capture duration")

    visual_samples = (_validate_adaptive_visual_samples(run_root, frame_ledger, rendered,
                                                        presented_rows, window)
                      if adaptive_capture else [])
    if any(not math.isfinite(value) or value <= 0 for value in presentation_intervals_ms):
        raise BundleError("presentation intervals must be finite and positive")
    repeated_frame_presentations = sum(left == right for left, right in zip(presented_frame_ids, presented_frame_ids[1:]))
    distinct_presented_frame_count = len(set(presented_frame_ids))
    cadence_measurement_seconds = window_end - window_start
    if cadence_measurement_seconds <= 0:
        raise BundleError("capture window duration must be positive")
    presented_frame_set = set(presented_frame_ids)
    unpresented_rendered_frames = len(set(rendered) - presented_frame_set)
    decreasing_frame_transitions = sum(right < left for left, right in zip(presented_frame_ids, presented_frame_ids[1:]))
    if decreasing_frame_transitions:
        raise BundleError("presented frame IDs must never move backwards")

    offscreen_rows = (_read_csv(run_root, "offscreen.csv") if frame_ledger is None
                      else _read_ledger_offscreen_csv(run_root, evidence_counts["offscreenSamples"]))
    if frame_ledger is not None:
        frame_digests = _validate_frame_ledger_rows(
            frame_ledger, evidence_counts, rendered, presented_rows, len(offscreen_rows), repeated_frame_presentations)
        if unpresented_rendered_frames:
            raise BundleError("complete producer frame-ledger has rendered frames without a presentation callback")
    offscreen_cpu = [_csv_number(row, "cpu_ms", "offscreen cpu_ms") for row in offscreen_rows]
    offscreen_gpu = [_csv_number(row, "gpu_ms", "offscreen gpu_ms") for row in offscreen_rows]
    offscreen_ids = [_csv_int(row, "sample_id", "offscreen sample_id", 1) for row in offscreen_rows]
    offscreen_times = [_csv_number(row, "elapsed_seconds", "offscreen elapsed_seconds") for row in offscreen_rows]
    if offscreen_ids != list(range(1, len(offscreen_ids) + 1)):
        raise BundleError("offscreen sample IDs must be contiguous from 1")
    if any(right <= left for left, right in zip(offscreen_times, offscreen_times[1:])):
        raise BundleError("offscreen sample times must increase strictly")
    if len(offscreen_rows) != evidence_counts["offscreenSamples"]:
        raise BundleError("captureEvidence.offscreenSamples does not match offscreen.csv")

    resource_rows, resource_digest = _resource_samples(
        run_root, frame_ledger, rendered, frame_digests if frame_ledger is not None else {})
    process_bytes: list[int] = []
    metal_bytes: list[int] = []
    thermals: list[str] = []
    resource_times: list[float] = []
    for row in resource_rows:
        process_bytes.append(_csv_int(row, "process_bytes", "resource process_bytes", 1))
        metal_bytes.append(_csv_int(row, "metal_bytes", "resource metal_bytes", 0))
        thermal = _required_string(row.get("thermal_state"), "resource thermal_state", 32)
        if thermal not in THERMAL_STATES:
            raise BundleError("thermal_state must be nominal, fair, serious, or critical")
        thermals.append(thermal)
        resource_time = _csv_number(row, "elapsed_seconds", "resource elapsed_seconds")
        if not window_start <= resource_time <= window_end:
            raise BundleError("resource sample timestamp is outside the measured capture window")
        resource_times.append(resource_time)
    resource_ids = [_csv_int(row, "sample_id", "resource sample_id", 1) for row in resource_rows]
    if resource_ids != list(range(1, len(resource_ids) + 1)):
        raise BundleError("resource sample IDs must be contiguous from 1")
    if any(right <= left for left, right in zip(resource_times, resource_times[1:])):
        raise BundleError("resource sample times must increase strictly")
    if any(right - left > 2 for left, right in zip(resource_times, resource_times[1:])):
        raise MissingEvidenceError("resource sample gaps must not exceed two seconds")
    if resource_times[0] > window_start + 1 or resource_times[-1] < window_end - 1:
        raise MissingEvidenceError("resource samples must cover the measured capture from start through finish")

    if preparing and prepare_current_device:
        if resource_digest is None:
            raise MissingEvidenceError("fixed replay preparation requires resource-binding.json")
        manifest["pixelEvidence"] = _fixed_pixel_evidence(quality_options, frame_digests, target_fps,
                                                         presented_frame_ids)
    elif preparing:
        if not visual_samples:
            raise MissingEvidenceError("manifest preparation requires a presented visual sample")
        first = min(visual_samples, key=lambda sample: sample["frameId"])
        manifest["pixelEvidence"] = {key: first[key] for key in ("frameId", "internalPNG", "outputPNG")}
    pixel_evidence = _required_object(manifest.get("pixelEvidence"), "pixelEvidence")
    _require_keys(pixel_evidence, {"frameId", "internalPNG", "outputPNG"}, "pixelEvidence")
    key_frame_id = _required_int(pixel_evidence.get("frameId"), "pixelEvidence.frameId", 1)
    if key_frame_id not in rendered:
        raise BundleError("pixelEvidence.frameId must identify a rendered frame")
    key_frame = rendered[key_frame_id]
    pixel_results: dict[str, Any] = {}
    if adaptive_capture:
        matching_samples = [sample for sample in visual_samples if sample["frameId"] == key_frame_id]
        if len(matching_samples) != 1:
            raise BundleError("pixelEvidence.frameId must identify one adaptive visual sample")
        sample = matching_samples[0]
        for kind in ("internal", "output"):
            if pixel_evidence.get(f"{kind}PNG") != sample[f"{kind}PNG"]:
                raise BundleError("pixelEvidence paths must name its referenced adaptive visual sample")
            pixel_results[kind] = {"path": sample[f"{kind}PNG"],
                                   "pixelSha256": sample[f"{kind}PixelSha256"],
                                   **sample[f"{kind}Pixels"]}
    else:
        for kind in ("internal", "output"):
            pixel_path = _safe_file(run_root, pixel_evidence.get(f"{kind}PNG"),
                                    f"pixelEvidence.{kind}PNG", 64 * 1_048_576)
            image_width, image_height, image_sha = _png_pixels(pixel_path)
            image_size = (image_width, image_height)
            expected_size = key_frame["dimensions"][:2] if kind == "internal" else key_frame["dimensions"][2:]
            expected_sha = key_frame[f"{kind}PixelSha256"]
            if image_sha != expected_sha or image_size != expected_size:
                raise BundleError(f"{kind} pixel artifact hash or dimensions do not match frame {key_frame_id}")
            pixel_results[kind] = {"path": str(pixel_path.relative_to(run_root.resolve(strict=True))),
                                   "pixelSha256": image_sha,
                                   "width": image_size[0], "height": image_size[1]}

    target_budget_ms = 1000.0 / target_fps
    repeated_output_hashes = None if adaptive_capture else sum(
        rendered[left]["outputPixelSha256"] == rendered[right]["outputPixelSha256"]
        for left, right in zip(presented_frame_ids, presented_frame_ids[1:])
    )
    tier_measurements: dict[str, Any] | None = None
    if adaptive_capture:
        tier_measurements = {}
        usage = _required_object(frame_ledger["evidence"].get("tierUsage"), "tierUsage")
        _require_keys(usage, {tier["id"] for tier in adaptive_policy["internalTiers"]}, "tierUsage")
        presented_fresh_frame_ids = presented_frame_set
        for tier in adaptive_policy["internalTiers"]:
            tier_id = tier["id"]
            tier_frames = [frame for frame in rendered.values() if frame["internalTierId"] == tier_id]
            tier_presented = [frame_id for frame_id in presented_fresh_frame_ids
                              if rendered[frame_id]["internalTierId"] == tier_id]
            # Recompute from validated rows. The initial tier is not a transition.
            label = f"tierUsage.{tier_id}"
            reported = _required_object(usage[tier_id], label)
            expected = {
                "renderedFrames": len(tier_frames),
                "distinctPresentedFrames": len(tier_presented),
                "transitionsIntoTier": sum(frame["transitionReason"] is not None
                                           and frame["transitionReason"] != "initial" for frame in tier_frames),
            }
            _require_keys(reported, set(expected) | {"presentedFreshFrameFPS"}, label)
            for key, count in expected.items():
                if _required_int(reported[key], f"{label}.{key}") != count:
                    raise BundleError(f"{label}.{key} does not match frame ledger")
            fps = len(tier_presented) / cadence_measurement_seconds
            if _required_number(reported["presentedFreshFrameFPS"], f"{label}.presentedFreshFrameFPS") != fps:
                raise BundleError(f"{label}.presentedFreshFrameFPS does not match frame ledger")
            tier_measurements[tier_id] = {
                "renderedFrames": len(tier_frames),
                "distinctPresentedFrames": len(tier_presented),
                "freshPresentationFPSContribution": fps,
                "timingMs": {
                    "renderCPU": _distribution([frame["cpuMs"] for frame in tier_frames]) if tier_frames else None,
                    "renderGPU": _distribution([frame["gpuMs"] for frame in tier_frames]) if tier_frames else None,
                },
                "visualSampleCount": sum(sample["internalTierId"] == tier_id for sample in visual_samples),
            }
    result = {
        "runId": run_id,
        "runIndex": run_index,
        "capturedAtUTC": captured_at,
        "hostProfile": profile_name,
        "machineModelIdentifier": model,
        **hardware,
        "source": {"commit": commit, "buildId": build_id, "binarySha256": binary_sha, "toolchain": toolchain},
        "route": {"routeId": route_id, "sha256": route_sha},
        "workload": {"sceneId": workload_id, "settingsSha256": settings_sha},
        "captureEvidence": evidence_counts,
        "captureWindow": {"startSeconds": window_start, "endSeconds": window_end, "clock": window["clock"]},
        "target": ({"outputMode": output_mode, "targetFPS": target_fps,
                    "internalTiers": adaptive_policy["internalTiers"],
                    "outputPixels": {"width": output_width, "height": output_height},
                    "reconstructionMethod": reconstruction_method,
                    "capturePolicy": adaptive_policy}
                   if adaptive_capture else
                   {"outputMode": output_mode, "targetFPS": target_fps,
                    "internalPixels": {"width": internal_width, "height": internal_height},
                    "outputPixels": {"width": output_width, "height": output_height},
                    "reconstructionMethod": reconstruction_method}),
        "pixelEvidence": {"frameId": key_frame_id, **pixel_results},
        "samples": {"offscreen": len(offscreen_rows), "rendered": len(rendered),
                    "presented": len(presented_rows), "presentationIntervals": len(presentation_intervals_ms),
                    "resource": len(resource_rows)},
        "repeatedFramePresentations": repeated_frame_presentations,
        "distinctPresentedFrameCount": distinct_presented_frame_count,
        "cadenceMeasurementSeconds": cadence_measurement_seconds,
        "observedDistinctPresentedFrameFPS": distinct_presented_frame_count / cadence_measurement_seconds,
        "cadenceDefinition": "distinct rendered frame IDs with actual presentation callbacks divided by the fixed 180-second measured window",
        "unpresentedRenderedFrames": unpresented_rendered_frames,
        "consecutiveIdenticalOutputPixels": repeated_output_hashes,
        "offscreenTimingAvailable": bool(offscreen_rows),
        "timingMs": {"renderCPU": _distribution(cpu_ms), "renderGPU": _distribution(gpu_ms),
                     "offscreenCPU": _distribution(offscreen_cpu) if offscreen_cpu else None,
                     "offscreenGPU": _distribution(offscreen_gpu) if offscreen_gpu else None,
                     "presentationInterval": _distribution(presentation_intervals_ms)},
        "hitches": {"overTargetBudget": sum(value > target_budget_ms for value in presentation_intervals_ms),
                    "overOneAndHalfTargetBudget": sum(value > 1.5 * target_budget_ms
                                                       for value in presentation_intervals_ms),
                    "classification": "diagnostic-only; acceptance threshold unset"},
        "observedSampledPresentationFPS": 1000.0 / statistics.mean(presentation_intervals_ms),
        "memoryHighWaterBytes": {"processPhysicalFootprint": max(process_bytes), "metalAllocation": max(metal_bytes)},
        "thermal": {"start": thermals[0], "highest": max(thermals, key=lambda item: ["nominal", "fair", "serious", "critical"].index(item)),
                    "finish": thermals[-1]},
    }
    if adaptive_capture:
        result["visualSamples"] = visual_samples
        result["tierMeasurements"] = tier_measurements
        result["adaptiveCapturePolicy"] = adaptive_policy
    if frame_ledger is not None:
        ledger_evidence = frame_ledger["evidence"]
        result["frameLedgerEvidence"] = {
            "evidenceScope": ledger_evidence["evidenceScope"],
            "schemaVersion": frame_ledger["schemaVersion"],
            "captureId": frame_ledger["captureId"],
            "producerEvidenceSha256": frame_ledger["evidenceSha256"],
            "inputSha256": ledger_evidence["inputSha256"],
            "outputSha256": ledger_evidence["outputSha256"],
            "counts": ledger_evidence["counts"],
        }
        if resource_digest is not None:
            result["frameLedgerEvidence"]["resourceSamplesSha256"] = resource_digest
    return result


def _canonical_json_bytes(value: Any) -> bytes:
    try:
        return json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
    except (TypeError, UnicodeError, ValueError) as error:
        raise BundleError(f"value cannot be serialized as canonical UTF-8 JSON: {error}") from error


def _profile_timing_budget(value: Any, label: str) -> dict[str, float]:
    budget = _required_object(value, label)
    _require_keys(budget, {"p95", "p99", "max"}, label)
    result = {key: _required_number(budget.get(key), f"{label}.{key}") for key in ("p95", "p99", "max")}
    if not result["p95"] <= result["p99"] <= result["max"]:
        raise BundleError(f"{label} budgets must satisfy p95 <= p99 <= max")
    return result


def _validate_profile(profile: dict[str, Any]) -> dict[str, Any]:
    expected_keys = {"schemaVersion", "evidenceScope", "profileId", "profileVersion", "acceptedBy",
                     "acceptedAtUTC", "frozenAtUTC", "baseline", "target", "budgets", "visualReview",
                     "profileSha256"}
    _require_keys(profile, expected_keys, "qualification profile")
    if type(profile.get("schemaVersion")) is not int or profile["schemaVersion"] != QUALIFICATION_SCHEMA_VERSION:
        raise BundleError(f"qualification profile schemaVersion must be {QUALIFICATION_SCHEMA_VERSION}")
    evidence_scope = _required_string(profile.get("evidenceScope"), "evidenceScope", 16)
    if evidence_scope not in {"physical", "synthetic"}:
        raise BundleError("qualification profile evidenceScope must be physical or synthetic")
    profile_id = _required_string(profile.get("profileId"), "profileId", 64)
    adaptive_profile = profile_id in ADAPTIVE_PROFILE_HOSTS
    current_device = profile_id == "current_device"
    if profile_id not in PROFILES and not adaptive_profile and not current_device:
        raise BundleError("profileId must identify a supported host profile")
    if current_device and evidence_scope != "physical":
        raise BundleError("current_device qualification profile requires physical evidence scope")
    profile_version = _required_int(profile.get("profileVersion"), "profileVersion", 1)
    if profile_version > 2_147_483_647:
        raise BundleError("profileVersion exceeds the supported integer range")
    _required_string(profile.get("acceptedBy"), "acceptedBy", 128)
    accepted_at = _parse_route_start_utc(profile.get("acceptedAtUTC"), "acceptedAtUTC")
    frozen_at = _parse_route_start_utc(profile.get("frozenAtUTC"), "frozenAtUTC")
    if accepted_at > frozen_at:
        raise BundleError("acceptedAtUTC must be at or before frozenAtUTC")

    baseline = _required_object(profile.get("baseline"), "baseline")
    _require_keys(baseline, {"reportSha256", "description", "observedThroughUTC"}, "profile baseline")
    _validate_sha(baseline.get("reportSha256"), "baseline.reportSha256")
    _required_string(baseline.get("description"), "baseline.description", 512)
    observed_through = _parse_route_start_utc(baseline.get("observedThroughUTC"), "baseline.observedThroughUTC")
    if observed_through > accepted_at:
        raise BundleError("baseline.observedThroughUTC must be at or before acceptedAtUTC")

    target = _required_object(profile.get("target"), "profile target")
    target_keys = {"hostProfile", "source", "route", "workload", "renderTarget", "protocol"}
    if current_device:
        target_keys.add("hardwareScopeSha256")
    _require_keys(target, target_keys,
                  "profile target")
    if current_device:
        _validate_sha(target.get("hardwareScopeSha256"), "target.hardwareScopeSha256")
    expected_host_profile = ADAPTIVE_PROFILE_HOSTS.get(profile_id, profile_id)
    if target.get("hostProfile") != expected_host_profile:
        raise BundleError("profile target.hostProfile must match profileId")
    source = _required_object(target.get("source"), "profile target.source")
    _require_keys(source, {"commit", "buildId", "binarySha256", "toolchain"}, "profile target.source")
    commit = _required_string(source.get("commit"), "target.source.commit", 40)
    if not COMMIT.fullmatch(commit):
        raise BundleError("target.source.commit must be a full lowercase 40-character Git commit")
    _required_string(source.get("buildId"), "target.source.buildId", 256)
    _validate_sha(source.get("binarySha256"), "target.source.binarySha256")
    _required_string(source.get("toolchain"), "target.source.toolchain", 256)
    route = _required_object(target.get("route"), "profile target.route")
    _require_keys(route, {"routeId", "sha256"}, "profile target.route")
    _required_string(route.get("routeId"), "target.route.routeId", 128)
    _validate_sha(route.get("sha256"), "target.route.sha256")
    workload = _required_object(target.get("workload"), "profile target.workload")
    _require_keys(workload, {"sceneId", "settingsSha256"}, "profile target.workload")
    _required_string(workload.get("sceneId"), "target.workload.sceneId", 128)
    _validate_sha(workload.get("settingsSha256"), "target.workload.settingsSha256")

    render_target = _required_object(target.get("renderTarget"), "profile target.renderTarget")
    profile_facts = PROFILES.get(expected_host_profile)
    fps = _required_int(render_target.get("targetFPS"), "target.renderTarget.targetFPS", 1)
    if current_device and fps not in {30, 60, 120}:
        raise BundleError("current_device profile targetFPS must be 30, 60, or 120")
    if not current_device and fps != profile_facts["target_fps"]:
        raise BundleError(f"{profile_id} profile target must use {profile_facts['target_fps']} FPS")
    output_mode = render_target.get("outputMode")
    if current_device and output_mode != "native":
        raise BundleError("current_device profile requires native output")
    if not current_device and output_mode != profile_facts["output_mode"] and not adaptive_profile:
        raise BundleError(f"{profile_id} profile target must use {profile_facts['output_mode']} output")
    if adaptive_profile:
        _require_keys(render_target, {"outputMode", "targetFPS", "internalTiers", "outputPixels",
                                      "reconstructionMethod", "capturePolicy"}, "profile target.renderTarget")
        if output_mode != "reconstructed" or fps != 60:
            raise BundleError("adaptive M1 Max profiles must target reconstructed 4K output at 60 FPS")
        if render_target.get("internalTiers") != ADAPTIVE_INTERNAL_TIERS:
            raise BundleError("adaptive profile internalTiers must match the frozen M1 Max tier set")
        profile_policy = _validate_adaptive_policy(render_target.get("capturePolicy"),
                                                   "target.renderTarget.capturePolicy")
        if profile_policy["internalTiers"] != render_target["internalTiers"]:
            raise BundleError("adaptive profile capturePolicy tiers must match internalTiers")
        internal_size = None
        reconstruction_method = _required_string(render_target.get("reconstructionMethod"),
                                                 "target.renderTarget.reconstructionMethod", 128)
    else:
        _require_keys(render_target, {"outputMode", "targetFPS", "internalPixels", "outputPixels",
                                      "reconstructionMethod"}, "profile target.renderTarget")
        internal = _required_object(render_target.get("internalPixels"), "target.renderTarget.internalPixels")
        _require_keys(internal, {"width", "height"}, "target.renderTarget.internalPixels")
        internal_size = (_required_int(internal.get("width"), "target.renderTarget.internalPixels.width", 1),
                         _required_int(internal.get("height"), "target.renderTarget.internalPixels.height", 1))
    output = _required_object(render_target.get("outputPixels"), "target.renderTarget.outputPixels")
    _require_keys(output, {"width", "height"}, "target.renderTarget.outputPixels")
    output_size = (_required_int(output.get("width"), "target.renderTarget.outputPixels.width", 1),
                   _required_int(output.get("height"), "target.renderTarget.outputPixels.height", 1))
    if current_device and (output_size[0] > 3840 or output_size[1] > 2160):
        raise BundleError("current_device profile outputPixels must fit within 3840x2160")
    if not current_device and output_size != (3840, 2160):
        raise BundleError("profile outputPixels must be 3840x2160")
    reconstruction_method = render_target.get("reconstructionMethod")
    if adaptive_profile:
        if reconstruction_method == "":
            raise BundleError("adaptive profile must identify a qualified reconstruction method")
    elif output_mode == "native":
        if internal_size != output_size or reconstruction_method is not None:
            raise BundleError("native profile target must use matching internal and output pixels with no reconstruction")
    else:
        _required_string(reconstruction_method, "target.renderTarget.reconstructionMethod", 128)
        if internal_size[0] >= output_size[0] or internal_size[1] >= output_size[1]:
            raise BundleError("reconstructed profile target must use a smaller internal resolution")
    protocol = _required_object(target.get("protocol"), "profile target.protocol")
    _require_keys(protocol, {"warmupSeconds", "measuredSeconds", "requiredRuns", "routeAndBuildMustMatch",
                            "routeStartsMustNotOverlap"}, "profile target.protocol")
    if (_required_int(protocol.get("warmupSeconds"), "target.protocol.warmupSeconds", 1) != WARMUP_SECONDS
            or _required_int(protocol.get("measuredSeconds"), "target.protocol.measuredSeconds", 1) != MEASURED_SECONDS
            or _required_int(protocol.get("requiredRuns"), "target.protocol.requiredRuns", 1) != len(RUN_NAMES)
            or protocol.get("routeAndBuildMustMatch") is not True
            or protocol.get("routeStartsMustNotOverlap") is not True):
        raise BundleError("profile protocol must match the existing 60-second warmup, 180-second measurement, and three runs")

    budgets = _required_object(profile.get("budgets"), "profile budgets")
    _require_keys(budgets, {"renderCPUms", "renderGPUms", "presentationIntervalMs", "minimumObservedPresentationFPS",
                            "hitches", "memoryBytes", "maximumThermalState"}, "profile budgets")
    for key in ("renderCPUms", "renderGPUms", "presentationIntervalMs"):
        _profile_timing_budget(budgets.get(key), f"budgets.{key}")
    minimum_fps = _required_number(budgets.get("minimumObservedPresentationFPS"),
                                   "budgets.minimumObservedPresentationFPS")
    if profile["evidenceScope"] == "physical" and minimum_fps != fps:
        raise BundleError("physical profile minimumObservedPresentationFPS must equal its existing targetFPS")
    hitches = _required_object(budgets.get("hitches"), "budgets.hitches")
    _require_keys(hitches, {"overTargetBudget", "overOneAndHalfTargetBudget"}, "budgets.hitches")
    _required_int(hitches.get("overTargetBudget"), "budgets.hitches.overTargetBudget")
    _required_int(hitches.get("overOneAndHalfTargetBudget"), "budgets.hitches.overOneAndHalfTargetBudget")
    memory = _required_object(budgets.get("memoryBytes"), "budgets.memoryBytes")
    _require_keys(memory, {"processPhysicalFootprint", "metalAllocation"}, "budgets.memoryBytes")
    process_footprint_budget = _required_int(memory.get("processPhysicalFootprint"),
                                             "budgets.memoryBytes.processPhysicalFootprint", 1)
    if profile_id == "m1_max_32gb_8gib_game_footprint" \
            and process_footprint_budget != GAME_PROCESS_FOOTPRINT_LIMIT_BYTES:
        raise BundleError("the M1 Max 8 GiB game-footprint profile must use the owner-set 8 GiB process limit")
    _required_int(memory.get("metalAllocation"), "budgets.memoryBytes.metalAllocation", 1)
    maximum_thermal_state = _required_string(budgets.get("maximumThermalState"),
                                             "budgets.maximumThermalState", 16)
    if maximum_thermal_state not in THERMAL_STATES:
        raise BundleError("budgets.maximumThermalState must be a known thermal state")
    visual_review = _required_object(profile.get("visualReview"), "profile visualReview")
    _require_keys(visual_review, {"criteriaId"}, "profile visualReview")
    _required_string(visual_review.get("criteriaId"), "visualReview.criteriaId", 128)

    supplied_digest = _validate_sha(profile.get("profileSha256"), "profileSha256")
    digest_payload = dict(profile)
    del digest_payload["profileSha256"]
    expected_digest = hashlib.sha256(_canonical_json_bytes(digest_payload)).hexdigest()
    if supplied_digest != expected_digest:
        raise BundleError("profileSha256 does not match the canonical frozen profile contents")
    return profile


def _read_profile(path: Path) -> dict[str, Any]:
    if path.is_symlink():
        raise BundleError("qualification profile must not be a symlink")
    try:
        resolved = path.resolve(strict=True)
        if not resolved.is_file():
            raise BundleError("qualification profile must be a regular file")
        if resolved.stat().st_size > MAX_JSON_BYTES:
            raise BundleError("qualification profile exceeds 1 MiB")
    except FileNotFoundError as error:
        raise MissingEvidenceError("qualification profile is missing") from error
    except OSError as error:
        raise BundleError(f"cannot inspect qualification profile: {error}") from error
    return _validate_profile(_read_json(resolved))


def _profile_mismatches(report: dict[str, Any], profile: dict[str, Any]) -> list[str]:
    target = profile["target"]
    mismatches: list[str] = []
    if report.get("hostProfile") != target["hostProfile"]:
        mismatches.append("hostProfile does not match the frozen profile")
    if profile["profileId"] == "current_device" and report.get("hardwareScopeSha256") != target["hardwareScopeSha256"]:
        mismatches.append("hardwareScopeSha256 does not match the frozen profile")
    for key in ("commit", "buildId", "binarySha256", "toolchain"):
        if report.get("source", {}).get(key) != target["source"][key]:
            mismatches.append(f"source.{key} does not match the frozen profile")
    for report_name, profile_name in (("route", "route"), ("workload", "workload"), ("target", "renderTarget"),
                                      ("protocol", "protocol")):
        if report.get(report_name) != target[profile_name]:
            mismatches.append(f"{report_name} does not match the frozen profile")
    return mismatches


def _read_visual_review(run_root: Path, run: dict[str, Any], profile: dict[str, Any]) -> tuple[str, str | None]:
    try:
        path = _safe_file(run_root, "visual-review.json", "visual-review.json", MAX_JSON_BYTES)
        review = _read_json(path)
    except MissingEvidenceError:
        return "missing", "visual-review.json is required by the frozen profile"
    except BundleError as error:
        return "invalid", f"visual-review.json is invalid: {error}"

    try:
        adaptive = run.get("frameLedgerEvidence", {}).get("schemaVersion") == ADAPTIVE_SCHEMA_VERSION
        if adaptive:
            _require_keys(review, {"schemaVersion", "profileId", "profileVersion", "profileSha256", "runId",
                                   "criteriaId", "reviewer", "reviewedAtUTC", "samples"}, "visual review")
            if type(review.get("schemaVersion")) is not int or review["schemaVersion"] != 2:
                raise BundleError("adaptive visual review schemaVersion must be 2")
            if review.get("profileId") != profile["profileId"] or review.get("profileVersion") != profile["profileVersion"]:
                raise BundleError("visual review profile identity does not match the frozen profile")
            if type(review.get("profileVersion")) is not int or review["profileVersion"] < 1:
                raise BundleError("visual review profileVersion must be a positive integer")
            if review.get("profileSha256") != profile["profileSha256"]:
                raise BundleError("visual review profile digest does not match the frozen profile")
            if review.get("runId") != run["runId"]:
                raise BundleError("visual review runId does not match the capture")
            if review.get("criteriaId") != profile["visualReview"]["criteriaId"]:
                raise BundleError("visual review criteriaId does not match the frozen profile")
            _required_string(review.get("reviewer"), "visual review.reviewer", 128)
            reviewed_at = _parse_route_start_utc(review.get("reviewedAtUTC"), "visual review.reviewedAtUTC")
            samples = review.get("samples")
            if not isinstance(samples, list) or len(samples) != len(run.get("visualSamples", [])) or not samples:
                raise BundleError("adaptive visual review must include every captured visual sample exactly once")
            expected_samples = {sample["sampleId"]: sample for sample in run["visualSamples"]}
            seen: set[str] = set()
            decisions: list[str] = []
            for index, value in enumerate(samples):
                item = _required_object(value, f"visual review.samples[{index}]")
                _require_keys(item, {"sampleId", "frameId", "internalTierId", "outputPixelSha256", "decision"},
                              f"visual review.samples[{index}]")
                sample_id = _required_string(item.get("sampleId"), f"visual review.samples[{index}].sampleId", 128)
                frame_id = _required_int(item.get("frameId"),
                                         f"visual review.samples[{index}].frameId", 1)
                expected = expected_samples.get(sample_id)
                if expected is None or sample_id in seen:
                    raise BundleError("visual review sample identity is missing, duplicated, or unknown")
                if (frame_id != expected["frameId"]
                        or item.get("internalTierId") != expected["internalTierId"]
                        or _validate_sha(item.get("outputPixelSha256"), "visual review outputPixelSha256")
                            != expected["outputPixelSha256"]):
                    raise BundleError("visual review sample identity or pixel digest does not match the capture")
                decision = item.get("decision")
                if decision not in {"pass", "fail"}:
                    raise BundleError("visual review sample decision must be pass or fail")
                decisions.append(decision)
                seen.add(sample_id)
            if seen != set(expected_samples):
                raise BundleError("visual review does not cover every captured tier sample")
            run_started_at = _parse_route_start_utc(run["capturedAtUTC"], "capturedAtUTC")
            try:
                latest_visual_sample_seconds = max(
                    (sample["sampledAtSeconds"] for sample in run.get("visualSamples", [])),
                    default=WARMUP_SECONDS + MEASURED_SECONDS,
                )
                review_after_seconds = max(WARMUP_SECONDS + MEASURED_SECONDS, latest_visual_sample_seconds)
                run_finished_at = run_started_at + timedelta(seconds=review_after_seconds)
            except OverflowError as error:
                raise BundleError("capturedAtUTC is too late to represent visual sample completion") from error
            if reviewed_at < run_finished_at:
                raise BundleError("visual review must occur after capture and all sampled pixels are available")
            return ("fail" if "fail" in decisions else "pass"), None

        _require_keys(review, {"schemaVersion", "profileId", "profileVersion", "profileSha256", "runId",
                              "outputPixelSha256", "criteriaId", "decision", "reviewer", "reviewedAtUTC"},
                      "visual review")
        if type(review.get("schemaVersion")) is not int or review["schemaVersion"] != QUALIFICATION_SCHEMA_VERSION:
            raise BundleError("visual review schemaVersion must be 1")
        if review.get("profileId") != profile["profileId"] or review.get("profileVersion") != profile["profileVersion"]:
            raise BundleError("visual review profile identity does not match the frozen profile")
        if type(review.get("profileVersion")) is not int or review["profileVersion"] < 1:
            raise BundleError("visual review profileVersion must be a positive integer")
        if review.get("profileSha256") != profile["profileSha256"]:
            raise BundleError("visual review profile digest does not match the frozen profile")
        if review.get("runId") != run["runId"]:
            raise BundleError("visual review runId does not match the capture")
        pixel_digest = _validate_sha(review.get("outputPixelSha256"), "visual review.outputPixelSha256")
        if pixel_digest != run["pixelEvidence"]["output"]["pixelSha256"]:
            raise BundleError("visual review pixel digest does not match the captured output frame")
        if review.get("criteriaId") != profile["visualReview"]["criteriaId"]:
            raise BundleError("visual review criteriaId does not match the frozen profile")
        if review.get("decision") not in {"pass", "fail"}:
            raise BundleError("visual review decision must be pass or fail")
        _required_string(review.get("reviewer"), "visual review.reviewer", 128)
        reviewed_at = _parse_route_start_utc(review.get("reviewedAtUTC"), "visual review.reviewedAtUTC")
        run_started_at = _parse_route_start_utc(run["capturedAtUTC"], "capturedAtUTC")
        try:
            run_finished_at = run_started_at + timedelta(seconds=WARMUP_SECONDS + MEASURED_SECONDS)
        except OverflowError as error:
            raise BundleError("capturedAtUTC is too late to represent completion of the capture run") from error
        if reviewed_at < run_finished_at:
            raise BundleError("visual review must occur after the capture run completes")
    except (BundleError, KeyError, TypeError) as error:
        return "invalid", f"visual-review.json is invalid: {error}"
    return review["decision"], None


def _comparison(metric: str, measured: float | int | str, threshold: float | int | str, unit: str,
                *, operator: str = "<=", thermal: bool = False) -> dict[str, Any]:
    if thermal:
        passed = THERMAL_RANK[measured] <= THERMAL_RANK[threshold]
    elif operator == "<=":
        passed = measured <= threshold
    elif operator == ">=":
        passed = measured >= threshold
    else:
        raise BundleError(f"unsupported comparison operator: {operator}")
    return {"metric": metric, "measured": measured, "threshold": threshold, "unit": unit,
            "operator": operator, "verdict": "pass" if passed else "fail"}


def _evaluate_run(run_root: Path, run: dict[str, Any], profile: dict[str, Any],
                  profile_mismatches: list[str]) -> dict[str, Any]:
    checks: list[dict[str, Any]] = []
    missing: list[str] = []
    reasons = list(profile_mismatches)
    try:
        captured_at = _parse_route_start_utc(run.get("capturedAtUTC"), "capturedAtUTC")
        frozen_at = _parse_route_start_utc(profile["frozenAtUTC"], "frozenAtUTC")
        if captured_at <= frozen_at:
            reasons.append("capture began before the profile was frozen")
    except BundleError as error:
        reasons.append(f"capture/profile timestamps are invalid: {error}")
    if profile["evidenceScope"] == "physical":
        model = run["machineModelIdentifier"]
        if model.strip().casefold().startswith(("virtualmac", "synthetic")):
            reasons.append(f"machine model {model!r} identifies a virtual or synthetic host")
        ledger_evidence = run.get("frameLedgerEvidence")
        if ledger_evidence is None:
            missing.append("producer frame-ledger scope is required for a physical profile")
        elif ledger_evidence["evidenceScope"] != "physical":
            reasons.append("producer frame-ledger evidence is synthetic and cannot satisfy a physical profile")
        elif ledger_evidence.get("schemaVersion") == ADAPTIVE_SCHEMA_VERSION and not ledger_evidence.get("resourceSamplesSha256"):
            missing.append("physical adaptive qualification requires resource-binding.json")

    if reasons:
        return {"runId": run.get("runId"), "runIndex": run.get("runIndex"), "tier": profile["profileId"],
                "evidenceValidity": "invalid", "verdict": "invalid_evidence", "checks": [],
                "missingEvidence": [], "reasons": reasons}

    timing = run.get("timingMs")
    budget_map = (("renderCPUms", "renderCPU", "ms"), ("renderGPUms", "renderGPU", "ms"),
                  ("presentationIntervalMs", "presentationInterval", "ms"))
    if not isinstance(timing, dict):
        missing.append("timing samples")
        timing = {}
    for budget_name, report_name, unit in budget_map:
        measured_distribution = timing.get(report_name)
        thresholds = profile["budgets"][budget_name]
        if not isinstance(measured_distribution, dict):
            missing.append(f"{report_name} samples")
            continue
        for percentile in ("p95", "p99", "max"):
            if percentile not in measured_distribution:
                missing.append(f"{report_name}.{percentile}")
                continue
            checks.append(_comparison(f"timingMs.{report_name}.{percentile}", measured_distribution[percentile],
                                      thresholds[percentile], unit))

    distinct_frame_fps = run.get("observedDistinctPresentedFrameFPS")
    if distinct_frame_fps is None:
        missing.append("distinct presented rendered-frame cadence")
    else:
        checks.append(_comparison("observedDistinctPresentedFrameFPS", distinct_frame_fps,
                                  profile["budgets"]["minimumObservedPresentationFPS"], "frames/second",
                                  operator=">="))

    hitches = run.get("hitches")
    hitch_budget = profile["budgets"]["hitches"]
    if not isinstance(hitches, dict):
        missing.append("hitch counts")
    else:
        for key in ("overTargetBudget", "overOneAndHalfTargetBudget"):
            if key not in hitches:
                missing.append(f"hitches.{key}")
                continue
            checks.append(_comparison(f"hitches.{key}", hitches[key], hitch_budget[key], "intervals"))

    memory = run.get("memoryHighWaterBytes")
    memory_budget = profile["budgets"]["memoryBytes"]
    if not isinstance(memory, dict):
        missing.append("memory high-water samples")
    else:
        for key in ("processPhysicalFootprint", "metalAllocation"):
            if key not in memory:
                missing.append(f"memoryHighWaterBytes.{key}")
                continue
            checks.append(_comparison(f"memoryHighWaterBytes.{key}", memory[key], memory_budget[key], "bytes"))

    thermal = run.get("thermal")
    if not isinstance(thermal, dict) or thermal.get("highest") not in THERMAL_STATES:
        missing.append("thermal samples")
    else:
        checks.append(_comparison("thermal.highest", thermal["highest"], profile["budgets"]["maximumThermalState"],
                                  "thermal-state", thermal=True))

    review_decision, review_error = _read_visual_review(run_root, run, profile)
    if review_error is not None and review_decision == "missing":
        missing.append(review_error)
        checks.append({"metric": "visualReview.decision", "measured": None, "threshold": "pass",
                       "unit": "review-decision", "operator": "==", "verdict": "missing"})
    elif review_error is not None:
        reasons.append(review_error)
        checks.append({"metric": "visualReview.decision", "measured": None, "threshold": "pass",
                       "unit": "review-decision", "operator": "==", "verdict": "invalid"})
    else:
        checks.append({"metric": "visualReview.decision", "measured": review_decision, "threshold": "pass",
                       "unit": "review-decision", "operator": "==",
                       "verdict": "pass" if review_decision == "pass" else "fail"})

    failed = any(check["verdict"] == "fail" for check in checks)
    if reasons:
        validity, verdict = "invalid", "invalid_evidence"
    elif missing:
        validity, verdict = "missing", "missing_evidence"
    elif failed:
        validity, verdict = "valid", "failed"
    else:
        validity, verdict = "valid", "pass"
    return {"runId": run.get("runId"), "runIndex": run.get("runIndex"), "tier": profile["profileId"],
            "evidenceValidity": validity, "verdict": verdict, "checks": checks,
            "missingEvidence": missing, "reasons": reasons}


def _diagnostic_qualification() -> dict[str, Any]:
    return {"schemaVersion": QUALIFICATION_SCHEMA_VERSION, "status": "diagnostic_only",
            "reason": "No frozen qualification profile was supplied; performance targets remain unverified."}


def _evaluate_profile(report: dict[str, Any], bundle: Path, profile: dict[str, Any]) -> dict[str, Any]:
    mismatches = _profile_mismatches(report, profile)
    results = [_evaluate_run(bundle / RUN_NAMES[index], run, profile, mismatches)
               for index, run in enumerate(report["runs"])]
    if any(result["evidenceValidity"] == "invalid" for result in results):
        status = "invalid_evidence"
    elif any(result["evidenceValidity"] == "missing" for result in results):
        status = "missing_evidence"
    elif any(result["verdict"] == "failed" for result in results):
        status = "failed"
    elif profile["evidenceScope"] == "synthetic":
        status = "synthetic_only"
    else:
        status = "qualified"
    return {"schemaVersion": QUALIFICATION_SCHEMA_VERSION, "status": status,
            "tier": profile["profileId"], "profile": {"id": profile["profileId"],
            "version": profile["profileVersion"], "sha256": profile["profileSha256"],
            "frozenAtUTC": profile["frozenAtUTC"], "acceptedBy": profile["acceptedBy"],
            "baselineReportSha256": profile["baseline"]["reportSha256"]}, "runs": results}


def _missing_profile_qualification() -> dict[str, Any]:
    return {"schemaVersion": QUALIFICATION_SCHEMA_VERSION, "status": "missing_evidence",
            "reason": "The explicitly requested frozen qualification profile is missing.", "runs": []}


def _invalid_profile_qualification(error: BundleError) -> dict[str, Any]:
    return {"schemaVersion": QUALIFICATION_SCHEMA_VERSION, "status": "invalid_profile",
            "reason": str(error), "runs": []}


def prepare_run(run_root: Path, *, current_device: bool) -> dict[str, Any]:
    """Derive only ledger-owned fields in a private, quiescent run directory."""
    if run_root.name not in RUN_NAMES or run_root.is_symlink() or not run_root.is_dir():
        raise BundleError("expected a regular run-01, run-02 or run-03 directory")
    destination = run_root / "run.json"
    if destination.exists() or destination.is_symlink():
        raise BundleError("run.json already exists")
    draft = _read_json(_safe_file(run_root, "run-input.json", "run-input.json", MAX_JSON_BYTES))
    run = _validate_run(run_root, run_root.name, draft=draft, prepare_current_device=current_device)
    encoded = (json.dumps(draft, sort_keys=True, separators=(",", ":"), ensure_ascii=False,
                          allow_nan=False) + "\n").encode("utf-8")
    if len(encoded) > MAX_JSON_BYTES:
        raise BundleError("prepared run.json exceeds 1 MiB")
    # Close before publication. A competing publisher must never be overwritten.
    with tempfile.TemporaryDirectory(dir=run_root, prefix=".prepare-") as staging:
        staged = Path(staging) / "run.json"
        with staged.open("xb") as handle:
            os.fchmod(handle.fileno(), 0o600)
            handle.write(encoded)
        os.link(staged, destination)
    return {"status": "manifest_prepared", "runIndex": draft["runIndex"],
            "manifestSha256": hashlib.sha256(encoded).hexdigest(),
            "renderedFrames": run["captureEvidence"]["renderedFrames"],
            "visualSamples": 1 if current_device else len(run["visualSamples"]), "performanceTargets": "unverified"}


def prepare_adaptive_run(run_root: Path) -> dict[str, Any]:
    return prepare_run(run_root, current_device=False)


def build_report(bundle: Path) -> dict[str, Any]:
    try:
        root = bundle.resolve(strict=True)
    except FileNotFoundError as error:
        raise MissingEvidenceError(f"bundle directory does not exist: {error}") from error
    except OSError as error:
        raise BundleError(f"bundle directory does not exist: {error}") from error
    if not root.is_dir():
        raise BundleError("bundle path must be a directory")
    runs: list[dict[str, Any]] = []
    run_ids: set[str] = set()
    previous_start: datetime | None = None
    minimum_separation = WARMUP_SECONDS + MEASURED_SECONDS
    for name in RUN_NAMES:
        run_root = root / name
        if not run_root.is_dir() or run_root.is_symlink():
            if not run_root.exists() and not run_root.is_symlink():
                raise MissingEvidenceError(f"bundle is missing required directory {name}")
            raise BundleError(f"bundle must contain regular directory {name}")
        run = _validate_run(run_root, name)
        if run["runId"] in run_ids:
            raise BundleError("runId values must be unique")
        run_ids.add(run["runId"])
        route_start = _parse_route_start_utc(run["capturedAtUTC"])
        if previous_start is not None and (route_start - previous_start).total_seconds() < minimum_separation:
            raise BundleError(f"{name} route starts overlap or are out of order; "
                              f"capturedAtUTC must be at least {minimum_separation} seconds after the previous run")
        previous_start = route_start
        # A v2 sample can complete after the measurement window. The next
        # capture cannot start while the preceding run still owns that work.
        minimum_separation = max(
            WINDOW_END,
            max((sample["sampledAtSeconds"] for sample in run.get("visualSamples", [])),
                default=WINDOW_END),
        )
        runs.append(run)
    adaptive_capture_required = any(
        run["hostProfile"] == "m1_max_32gb"
        and run["target"].get("targetFPS") == 60
        and run["target"].get("outputMode") == "reconstructed"
        and run["target"].get("outputPixels") == {"width": 3840, "height": 2160}
        for run in runs
    )
    ledger_presence = ["frameLedgerEvidence" in run for run in runs]
    if adaptive_capture_required and not all(ledger_presence):
        raise MissingEvidenceError(
            "reconstructed M1 Max 4K/60 requires adaptive frame-ledger schema v2 for all three runs"
        )
    if any(ledger_presence) and not all(ledger_presence):
        raise MissingEvidenceError("frameLedgerPath must be present for all three runs when using producer evidence")
    if all(ledger_presence):
        ledger_versions = {run["frameLedgerEvidence"]["schemaVersion"] for run in runs}
        if len(ledger_versions) != 1:
            raise BundleError("all three producer sidecars must use the same schemaVersion")
        ledger_version = next(iter(ledger_versions))
        if adaptive_capture_required and ledger_version != ADAPTIVE_SCHEMA_VERSION:
            raise BundleError("reconstructed M1 Max 4K/60 requires adaptive frame-ledger schema v2")
        if ledger_version == ADAPTIVE_SCHEMA_VERSION:
            capture_ids = [run["frameLedgerEvidence"]["captureId"] for run in runs]
            if len(set(capture_ids)) != len(capture_ids):
                raise BundleError("each adaptive run must have a unique producer captureId")
        # A capture UUID alone cannot establish separate source event streams.
        # Keep the v1 duplicate-stream guard for both ledger versions.
        inputs = {run["frameLedgerEvidence"]["inputSha256"] for run in runs}
        if len(inputs) != len(runs):
            raise BundleError("each run must have a unique producer inputSha256")
        scopes = {run["frameLedgerEvidence"]["evidenceScope"] for run in runs}
        if len(scopes) != 1:
            raise BundleError("all three producer sidecars must use the same evidenceScope")
    first = runs[0]
    hardware_keys = ("machineModelIdentifier", "gpu", "gpuCapabilities", "memoryBytes",
                     "activeLogicalCPUCount", "macOSVersion", "displayID", "displayMode")
    for run in runs[1:]:
        for key in ("hostProfile", *hardware_keys, "source", "route", "target", "workload"):
            if run[key] != first[key]:
                raise BundleError(f"all three runs must share identical {key} evidence")
    hardware_scope = {key: first[key] for key in hardware_keys}
    return {
        "schemaVersion": (2 if first.get("frameLedgerEvidence", {}).get("schemaVersion")
                          == ADAPTIVE_SCHEMA_VERSION else SCHEMA_VERSION),
        "bundle": root.name,
        "evidenceStatus": "complete",
        "performanceTargets": {"status": "unverified", "reason": "This report defines evidence completeness; baseline quality floors and failure thresholds are not set."},
        "protocol": {"warmupSeconds": WARMUP_SECONDS, "measuredSeconds": MEASURED_SECONDS,
                     "requiredRuns": 3, "routeAndBuildMustMatch": True,
                     "routeStartsMustNotOverlap": True},
        "hostProfile": first["hostProfile"],
        **({"hardwareScopeSha256": hashlib.sha256(_canonical_json_bytes(hardware_scope)).hexdigest()}
           if first["hostProfile"] == "current_device" else {}),
        "target": first["target"],
        "source": first["source"],
        "route": first["route"],
        "workload": first["workload"],
        "runs": runs,
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("bundle", type=Path, nargs="?", help="directory containing run-01, run-02, and run-03")
    source.add_argument("--prepare-current-device-run", type=Path, metavar="RUN_DIR",
                        help="prepare run.json for one fixed native current_device replay with a physical v1 ledger")
    source.add_argument("--prepare-adaptive-run", type=Path, metavar="RUN_DIR",
                        help="validate one adaptive run and create run.json from run-input.json and its v2 ledger")
    source.add_argument("--preflight-m1-max-4k60", type=Path, metavar="HARDWARE_JSON",
                        help="check an aegis-demo --hardware-report file for fixed native 4K/60 eligibility only")
    source.add_argument("--preflight-current-device", nargs=4, metavar=("HARDWARE_JSON", "WIDTH", "HEIGHT", "FPS"),
                        help="check native current-device display eligibility only")
    parser.add_argument("--output", type=Path, help="optional JSON report path; the file must not already exist")
    parser.add_argument("--profile", type=Path,
                        help="optional versioned frozen qualification profile; without it, emit diagnostic-only evidence")
    args = parser.parse_args(argv)
    preparing = args.prepare_current_device_run or args.prepare_adaptive_run
    if preparing is not None:
        current_device = args.prepare_current_device_run is not None
        mode = "Current-device" if current_device else "Adaptive"
        if args.profile is not None or args.output is not None:
            parser.error("manifest preparation cannot be combined with --profile or --output")
        try:
            result = prepare_run(preparing, current_device=current_device)
        except MissingEvidenceError as error:
            print(f"{mode} run incomplete: {error}", file=sys.stderr)
            return 3
        except BundleError as error:
            print(f"{mode} run rejected: {error}", file=sys.stderr)
            return 2
        except OSError as error:
            print(f"{mode} run I/O failure (errno {error.errno}). Inspect inputs and destination.", file=sys.stderr)
            return 2
        print(json.dumps(result, sort_keys=True))
        return 0
    if args.preflight_m1_max_4k60 is not None or args.preflight_current_device:
        if args.profile is not None or args.output is not None:
            parser.error("hardware preflight cannot be combined with --profile or --output")
        try:
            if args.preflight_current_device:
                filename, *values = args.preflight_current_device
                if not all(v.isascii() and v.isdecimal() and len(v) <= 4 for v in values):
                    parser.error("expected integer pixel width, height and target FPS")
                report = _preflight_hardware(Path(filename), tuple(map(int, values)))
            else:
                report = _preflight_hardware(args.preflight_m1_max_4k60)
        except MissingEvidenceError as error:
            print(f"Hardware preflight missing evidence: {error}", file=sys.stderr)
            return 2
        except (BundleError, OSError) as error:
            print(f"Hardware preflight rejected: {error}", file=sys.stderr)
            return 2
        print(json.dumps(report, indent=2, sort_keys=True))
        return 0
    try:
        report = build_report(args.bundle)
        if args.profile is None:
            report["qualification"] = _diagnostic_qualification()
        else:
            report["performanceTargets"]["reason"] = (
                "The compatibility status remains unverified; see qualification.status for the frozen-profile verdict."
            )
            try:
                profile = _read_profile(args.profile)
            except MissingEvidenceError:
                report["qualification"] = _missing_profile_qualification()
            except BundleError as error:
                report["qualification"] = _invalid_profile_qualification(error)
            else:
                report["qualification"] = _evaluate_profile(report, args.bundle, profile)
        encoded = json.dumps(report, indent=2, sort_keys=True) + "\n"
        if len(encoded.encode("utf-8")) > MAX_REPORT_BYTES:
            raise BundleError(f"report exceeds {MAX_REPORT_BYTES} bytes")
        if args.output:
            with args.output.open("x", encoding="utf-8") as handle:
                handle.write(encoded)
        print(encoded, end="")
        status = report["qualification"]["status"]
        if status in {"qualified", "diagnostic_only"}:
            return 0
        if status in {"missing_evidence", "synthetic_only"}:
            return 3
        if status == "failed":
            return 4
        return 2
    except MissingEvidenceError as error:
        print(f"Capture bundle incomplete: {error}", file=sys.stderr)
        return 3 if args.profile is not None else 2
    except (BundleError, OSError) as error:
        print(f"Capture bundle rejected: {error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
