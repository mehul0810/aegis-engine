#!/usr/bin/env python3
"""Validate and summarize a three-run physical-Mac performance capture bundle."""

from __future__ import annotations

import argparse
import csv
from datetime import datetime
import hashlib
import io
import json
import math
from pathlib import Path, PurePosixPath
import re
import statistics
import sys
from typing import Any
import zlib

SCHEMA_VERSION = 1
RUN_NAMES = ("run-01", "run-02", "run-03")
WARMUP_SECONDS = 60
MEASURED_SECONDS = 180
MAX_JSON_BYTES = 1_048_576
MAX_CSV_BYTES = 16 * 1_048_576
MAX_CSV_ROWS = 100_000
MAX_JSON_NESTING_DEPTH = 64
MAX_DECODED_PNG_BYTES = 64 * 1_048_576
SHA256 = re.compile(r"^[0-9a-f]{64}$", re.ASCII)
COMMIT = re.compile(r"^[0-9a-f]{40}$", re.ASCII)
THERMAL_STATES = {"nominal", "fair", "serious", "critical"}
CSV_HEADERS = {
    "rendered-frames.csv": ["frame_id", "elapsed_seconds", "cpu_ms", "gpu_ms", "internal_width", "internal_height",
                            "output_width", "output_height", "internal_pixel_sha256", "output_pixel_sha256"],
    "presentations.csv": ["presentation_id", "frame_id", "presented_at_seconds"],
    "offscreen.csv": ["sample_id", "elapsed_seconds", "cpu_ms", "gpu_ms"],
    "resource-samples.csv": ["sample_id", "elapsed_seconds", "process_bytes", "metal_bytes", "thermal_state"],
}
PROFILES = {
    "m1_max_32gb": {"gpu_pattern": re.compile(r"\bM1 Max\b", re.I), "memory_gib": 32,
                     "target_fps": 60, "output_mode": "native"},
    "base_m1_8gb": {"gpu_pattern": re.compile(r"\bM1\b(?!.*\bMax\b)", re.I), "memory_gib": 8,
                    "target_fps": 30, "output_mode": "reconstructed"},
}


class BundleError(ValueError):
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


def _read_json(path: Path) -> dict[str, Any]:
    try:
        with path.open("rb") as handle:
            raw = handle.read(MAX_JSON_BYTES + 1)
    except OSError as error:
        raise BundleError(f"cannot read {path.name}: {error}") from error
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


def _parse_route_start_utc(value: Any) -> datetime:
    text = _required_string(value, "capturedAtUTC", 64)
    utc_timestamp = r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]{1,6})?(?:Z|\+00:00)"
    if re.fullmatch(utc_timestamp, text) is None:
        raise BundleError("capturedAtUTC must be an ISO-8601 UTC route-start timestamp")
    try:
        return datetime.fromisoformat(text[:-1] + "+00:00" if text.endswith("Z") else text)
    except ValueError as error:
        raise BundleError("capturedAtUTC must be an ISO-8601 UTC route-start timestamp") from error


def _required_int(value: Any, label: str, minimum: int = 0) -> int:
    if type(value) is not int or value < minimum:
        raise BundleError(f"{label} must be an integer >= {minimum}")
    return value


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
    except (OSError, ValueError) as error:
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


def _sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(65_536), b""):
            digest.update(chunk)
    return digest.hexdigest()


def _validate_sha(value: Any, label: str) -> str:
    text = _required_string(value, label, 64)
    if not SHA256.fullmatch(text):
        raise BundleError(f"{label} must be a lowercase SHA-256 hex digest")
    return text


def _read_csv(root: Path, name: str) -> list[dict[str, str]]:
    path = _safe_file(root, name, name, MAX_CSV_BYTES)
    try:
        with path.open("rb") as handle:
            raw = handle.read(MAX_CSV_BYTES + 1)
        if len(raw) > MAX_CSV_BYTES:
            raise BundleError(f"{name} exceeds {MAX_CSV_BYTES} bytes")
        text = raw.decode("utf-8")
    except (OSError, UnicodeDecodeError) as error:
        raise BundleError(f"{name} must be readable UTF-8 CSV: {error}") from error
    reader = csv.reader(io.StringIO(text, newline=""), strict=True)
    try:
        header = next(reader)
    except (StopIteration, csv.Error) as error:
        raise BundleError(f"{name} has no valid header") from error
    if header != CSV_HEADERS[name]:
        raise BundleError(f"{name} columns must be exactly: {','.join(CSV_HEADERS[name])}")
    rows: list[dict[str, str]] = []
    try:
        for row in reader:
            if len(rows) >= MAX_CSV_ROWS:
                raise BundleError(f"{name} exceeds {MAX_CSV_ROWS} data rows")
            if len(row) != len(header) or any(value == "" for value in row):
                raise BundleError(f"{name} line {reader.line_num} has missing or extra fields")
            rows.append(dict(zip(header, row)))
    except csv.Error as error:
        raise BundleError(f"{name} has malformed CSV: {error}") from error
    if not rows:
        raise BundleError(f"{name} contains no samples")
    return rows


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


def _rank(values: list[float], percentile: int) -> float:
    ordered = sorted(values)
    index = (len(ordered) * percentile + 99) // 100 - 1
    return ordered[index]


def _distribution(values: list[float]) -> dict[str, float]:
    return {"p50": _rank(values, 50), "p95": _rank(values, 95),
            "p99": _rank(values, 99), "max": max(values)}


def _png_pixels(path: Path) -> tuple[int, int, str]:
    try:
        with path.open("rb") as handle:
            raw = handle.read(64 * 1_048_576 + 1)
    except OSError as error:
        raise BundleError(f"cannot read pixel artifact {path.name}: {error}") from error
    if len(raw) > 64 * 1_048_576:
        raise BundleError(f"{path.name} exceeds 64 MiB")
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


def _validate_run(run_root: Path, expected_name: str) -> dict[str, Any]:
    manifest_path = _safe_file(run_root, "run.json", "run.json", MAX_JSON_BYTES)
    manifest = _read_json(manifest_path)
    _require_keys(manifest, {"schemaVersion", "runId", "runIndex", "capturedAtUTC", "hostProfile", "machine",
                             "capture", "captureWindow", "captureEvidence", "workload", "source", "route",
                             "hardwareReportPath", "pixelEvidence"}, "run.json")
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
    if profile is None:
        raise BundleError("hostProfile must be m1_max_32gb or base_m1_8gb")
    machine = _required_object(manifest.get("machine"), "machine")
    _require_keys(machine, {"modelIdentifier"}, "machine")
    model = _required_string(machine.get("modelIdentifier"), "machine.modelIdentifier", 128)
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
    if target_fps != profile["target_fps"]:
        raise BundleError(f"{profile_name} targetFPS must be {profile['target_fps']}")
    output_mode = _required_string(capture.get("outputMode"), "capture.outputMode", 32)
    if output_mode != profile["output_mode"]:
        raise BundleError(f"{profile_name} outputMode must be {profile['output_mode']}")
    internal_width = _required_int(capture.get("internalWidth"), "capture.internalWidth", 1)
    internal_height = _required_int(capture.get("internalHeight"), "capture.internalHeight", 1)
    output_width = _required_int(capture.get("outputWidth"), "capture.outputWidth", 1)
    output_height = _required_int(capture.get("outputHeight"), "capture.outputHeight", 1)
    if (output_width, output_height) != (3840, 2160):
        raise BundleError("capture output must be 3840x2160")
    reconstruction_method = capture.get("reconstructionMethod")
    if output_mode == "native":
        if (internal_width, internal_height) != (output_width, output_height) or reconstruction_method is not None:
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

    evidence = _required_object(manifest.get("captureEvidence"), "captureEvidence")
    evidence_keys = {"acceptedSubmissions", "callbacksReceived", "callbacksMissing", "invalidTimestamps",
                     "invalidPairs", "segmentBreaks", "excludedSubmissions", "presentationIntervals",
                     "renderedFrames", "offscreenSamples"}
    _require_keys(evidence, evidence_keys, "captureEvidence")
    evidence_counts = {key: _required_int(evidence.get(key), f"captureEvidence.{key}") for key in evidence_keys}
    if evidence_counts["acceptedSubmissions"] <= 0:
        raise BundleError("captureEvidence.acceptedSubmissions must be greater than zero")
    if evidence_counts["callbacksReceived"] + evidence_counts["callbacksMissing"] != evidence_counts["acceptedSubmissions"]:
        raise BundleError("capture callback counts must reconcile with accepted submissions")
    for key in ("callbacksMissing", "invalidTimestamps", "invalidPairs", "segmentBreaks", "excludedSubmissions"):
        if evidence_counts[key] != 0:
            raise BundleError(f"captureEvidence.{key} must be zero for a complete evidence bundle")

    workload = _required_object(manifest.get("workload"), "workload")
    _require_keys(workload, {"sceneId", "settingsPath", "settingsSha256"}, "workload")
    workload_id = _required_string(workload.get("sceneId"), "workload.sceneId", 128)
    settings_sha = _validate_sha(workload.get("settingsSha256"), "workload.settingsSha256")
    settings_path = _safe_file(run_root, workload.get("settingsPath"), "workload.settingsPath", MAX_JSON_BYTES)
    settings_document = _read_json(settings_path)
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
    if settings_path.read_bytes() != canonical_settings:
        raise BundleError("workload settings file must use canonical compact JSON")
    if _sha256(settings_path) != settings_sha:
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
    hardware = _read_json(hardware_path)
    if type(hardware.get("schemaVersion")) is not int or hardware["schemaVersion"] != 1:
        raise BundleError("NativeHardwareReport schemaVersion must be 1")
    macos_version = _required_string(hardware.get("macOSVersion"), "hardware.macOSVersion", 64)
    hardware_cpu_count = _required_int(hardware.get("activeLogicalCPUCount"), "hardware.activeLogicalCPUCount", 1)
    memory_bytes = _required_int(hardware.get("physicalMemoryBytes"), "hardware.physicalMemoryBytes", 1)
    gib = 1024 ** 3
    if (memory_bytes + gib // 2) // gib != profile["memory_gib"]:
        raise BundleError(f"{profile_name} requires {profile['memory_gib']} GiB unified memory")
    hardware_thermal = _required_string(hardware.get("thermalState"), "hardware.thermalState", 32)
    if hardware_thermal not in THERMAL_STATES:
        raise BundleError("hardware.thermalState must be nominal, fair, serious, or critical")
    gpu = _required_object(hardware.get("gpu"), "hardware.gpu")
    gpu_name = _required_string(gpu.get("name"), "hardware.gpu.name", 256)
    if profile["gpu_pattern"].search(gpu_name) is None:
        raise BundleError(f"hardware GPU {gpu_name!r} does not match {profile_name}")
    maximum_buffer_bytes = _required_int(gpu.get("maximumBufferBytes"), "hardware.gpu.maximumBufferBytes", 1)
    working_set_bytes = _required_int(gpu.get("recommendedWorkingSetBytes"), "hardware.gpu.recommendedWorkingSetBytes", 1)
    if gpu.get("unifiedMemory") is not True:
        raise BundleError("hardware.gpu.unifiedMemory must be true")
    display = _required_object(hardware.get("display"), "hardware.display")
    mode_width = _required_int(display.get("modeWidthPixels"), "hardware.display.modeWidthPixels", 1)
    mode_height = _required_int(display.get("modeHeightPixels"), "hardware.display.modeHeightPixels", 1)
    hardware_display_id = _required_int(display.get("displayID"), "hardware.display.displayID", 1)
    if hardware_display_id != capture_display_id:
        raise BundleError("capture.displayID must match the display in hardware-report.json")
    refresh = _required_int(display.get("advertisedMaximumFPS"), "hardware.display.advertisedMaximumFPS", 1)
    mode_refresh = _required_number(display.get("modeRefreshHz"), "hardware.display.modeRefreshHz", 1)
    if mode_width < output_width or mode_height < output_height or refresh < target_fps:
        raise BundleError("hardware display mode must support the requested output size and target cadence")
    if mode_refresh < target_fps:
        raise BundleError("active display mode refresh must support the requested target cadence")

    route_meta = _required_object(manifest.get("route"), "route")
    _require_keys(route_meta, {"routeId", "tracePath", "sha256"}, "route")
    route_path = _safe_file(run_root, route_meta.get("tracePath"), "route.tracePath", MAX_JSON_BYTES)
    route_sha = _validate_sha(route_meta.get("sha256"), "route.sha256")
    if _sha256(route_path) != route_sha:
        raise BundleError("route trace SHA-256 does not match run.json")
    route = _read_json(route_path)
    route_id = _validate_route(route, route_meta, WARMUP_SECONDS + MEASURED_SECONDS)

    rendered_rows = _read_csv(run_root, "rendered-frames.csv")
    rendered: dict[int, dict[str, Any]] = {}
    cpu_ms: list[float] = []
    gpu_ms: list[float] = []
    rendered_times: list[float] = []
    dimensions: tuple[int, int, int, int] | None = None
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
        if widths != (internal_width, internal_height, output_width, output_height):
            raise BundleError("rendered frame dimensions do not match run.json")
        if dimensions is not None and dimensions != widths:
            raise BundleError("rendered frame dimensions changed during the measured capture")
        dimensions = widths
        internal_sha = _validate_sha(row.get("internal_pixel_sha256"), "rendered internal_pixel_sha256")
        output_sha = _validate_sha(row.get("output_pixel_sha256"), "rendered output_pixel_sha256")
        rendered[frame_id] = {"elapsedSeconds": elapsed, "cpuMs": cpu, "gpuMs": gpu_time,
                              "internalPixelSha256": internal_sha, "outputPixelSha256": output_sha,
                              "dimensions": widths}
        cpu_ms.append(cpu)
        gpu_ms.append(gpu_time)
    if sorted(rendered) != list(range(1, len(rendered) + 1)):
        raise BundleError("rendered frame IDs must be contiguous from 1")
    if len(rendered) != evidence_counts["renderedFrames"]:
        raise BundleError("captureEvidence.renderedFrames does not match rendered-frames.csv")
    if rendered_times[0] > window_start + 1 or rendered_times[-1] < window_end - 1:
        raise BundleError("rendered frame stream does not cover the measured capture window")

    presented_rows = _read_csv(run_root, "presentations.csv")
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
        raise BundleError("at least two actual presentation timestamps are required")
    if len(presented_rows) != evidence_counts["callbacksReceived"]:
        raise BundleError("captureEvidence.callbacksReceived does not match presentations.csv")
    presentation_intervals_ms = [(right - left) * 1000 for left, right in zip(presentation_times, presentation_times[1:])]
    if len(presentation_intervals_ms) != evidence_counts["presentationIntervals"]:
        raise BundleError("captureEvidence.presentationIntervals does not match presentations.csv")
    if presentation_times[0] > window_start + 1 or presentation_times[-1] < window_end - 1:
        raise BundleError("presentation timestamps do not cover the measured capture duration")
    if any(not math.isfinite(value) or value <= 0 for value in presentation_intervals_ms):
        raise BundleError("presentation intervals must be finite and positive")
    repeated_frame_presentations = sum(left == right for left, right in zip(presented_frame_ids, presented_frame_ids[1:]))
    presented_frame_set = set(presented_frame_ids)
    unpresented_rendered_frames = len(set(rendered) - presented_frame_set)
    decreasing_frame_transitions = sum(right < left for left, right in zip(presented_frame_ids, presented_frame_ids[1:]))
    if decreasing_frame_transitions:
        raise BundleError("presented frame IDs must never move backwards")

    offscreen_rows = _read_csv(run_root, "offscreen.csv")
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

    resource_rows = _read_csv(run_root, "resource-samples.csv")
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
        raise BundleError("resource sample gaps must not exceed two seconds")
    if resource_times[0] > window_start + 1 or resource_times[-1] < window_end - 1:
        raise BundleError("resource samples must cover the measured capture from start through finish")

    pixel_evidence = _required_object(manifest.get("pixelEvidence"), "pixelEvidence")
    _require_keys(pixel_evidence, {"frameId", "internalPNG", "outputPNG"}, "pixelEvidence")
    key_frame_id = _required_int(pixel_evidence.get("frameId"), "pixelEvidence.frameId", 1)
    if key_frame_id not in rendered:
        raise BundleError("pixelEvidence.frameId must identify a rendered frame")
    key_frame = rendered[key_frame_id]
    pixel_results: dict[str, Any] = {}
    for kind in ("internal", "output"):
        pixel_path = _safe_file(run_root, pixel_evidence.get(f"{kind}PNG"), f"pixelEvidence.{kind}PNG", 64 * 1_048_576)
        image_width, image_height, image_sha = _png_pixels(pixel_path)
        image_size = (image_width, image_height)
        expected_size = key_frame["dimensions"][:2] if kind == "internal" else key_frame["dimensions"][2:]
        expected_sha = key_frame[f"{kind}PixelSha256"]
        if image_sha != expected_sha or image_size != expected_size:
            raise BundleError(f"{kind} pixel artifact hash or dimensions do not match frame {key_frame_id}")
        pixel_results[kind] = {"path": str(pixel_path.relative_to(run_root)), "pixelSha256": image_sha,
                               "width": image_size[0], "height": image_size[1]}

    target_budget_ms = 1000.0 / target_fps
    repeated_output_hashes = sum(
        rendered[left]["outputPixelSha256"] == rendered[right]["outputPixelSha256"]
        for left, right in zip(presented_frame_ids, presented_frame_ids[1:])
    )
    return {
        "runId": run_id,
        "runIndex": run_index,
        "capturedAtUTC": captured_at,
        "hostProfile": profile_name,
        "machineModelIdentifier": model,
        "displayID": capture_display_id,
        "gpu": gpu_name,
        "gpuCapabilities": {"maximumBufferBytes": maximum_buffer_bytes,
                            "recommendedWorkingSetBytes": working_set_bytes},
        "memoryBytes": memory_bytes,
        "activeLogicalCPUCount": hardware_cpu_count,
        "macOSVersion": macos_version,
        "displayMode": {"widthPixels": mode_width, "heightPixels": mode_height,
                        "refreshHz": mode_refresh, "advertisedMaximumFPS": refresh},
        "source": {"commit": commit, "buildId": build_id, "binarySha256": binary_sha, "toolchain": toolchain},
        "route": {"routeId": route_id, "sha256": route_sha},
        "workload": {"sceneId": workload_id, "settingsSha256": settings_sha},
        "captureEvidence": evidence_counts,
        "captureWindow": {"startSeconds": window_start, "endSeconds": window_end, "clock": window["clock"]},
        "target": {"outputMode": output_mode, "targetFPS": target_fps,
                   "internalPixels": {"width": internal_width, "height": internal_height},
                   "outputPixels": {"width": output_width, "height": output_height},
                   "reconstructionMethod": reconstruction_method},
        "pixelEvidence": {"frameId": key_frame_id, **pixel_results},
        "samples": {"offscreen": len(offscreen_rows), "rendered": len(rendered),
                    "presented": len(presented_rows), "presentationIntervals": len(presentation_intervals_ms),
                    "resource": len(resource_rows)},
        "repeatedFramePresentations": repeated_frame_presentations,
        "unpresentedRenderedFrames": unpresented_rendered_frames,
        "consecutiveIdenticalOutputPixels": repeated_output_hashes,
        "timingMs": {"renderCPU": _distribution(cpu_ms), "renderGPU": _distribution(gpu_ms),
                     "offscreenCPU": _distribution(offscreen_cpu), "offscreenGPU": _distribution(offscreen_gpu),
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


def build_report(bundle: Path) -> dict[str, Any]:
    try:
        root = bundle.resolve(strict=True)
    except OSError as error:
        raise BundleError(f"bundle directory does not exist: {error}") from error
    if not root.is_dir():
        raise BundleError("bundle path must be a directory")
    runs: list[dict[str, Any]] = []
    run_ids: set[str] = set()
    previous_start: datetime | None = None
    for name in RUN_NAMES:
        run_root = root / name
        if not run_root.is_dir() or run_root.is_symlink():
            raise BundleError(f"bundle must contain regular directory {name}")
        run = _validate_run(run_root, name)
        if run["runId"] in run_ids:
            raise BundleError("runId values must be unique")
        run_ids.add(run["runId"])
        route_start = _parse_route_start_utc(run["capturedAtUTC"])
        minimum_separation = WARMUP_SECONDS + MEASURED_SECONDS
        if previous_start is not None and (route_start - previous_start).total_seconds() < minimum_separation:
            raise BundleError(f"{name} route starts overlap or are out of order; "
                              f"capturedAtUTC must be at least {minimum_separation} seconds after the previous run")
        previous_start = route_start
        runs.append(run)
    first = runs[0]
    for run in runs[1:]:
        for key in ("hostProfile", "machineModelIdentifier", "displayID", "gpu", "gpuCapabilities", "memoryBytes",
                    "activeLogicalCPUCount", "macOSVersion", "displayMode", "source", "route", "target", "workload"):
            if run[key] != first[key]:
                raise BundleError(f"all three runs must share identical {key} evidence")
    return {
        "schemaVersion": SCHEMA_VERSION,
        "bundle": root.name,
        "evidenceStatus": "complete",
        "performanceTargets": {"status": "unverified", "reason": "This report defines evidence completeness; baseline quality floors and failure thresholds are not set."},
        "protocol": {"warmupSeconds": WARMUP_SECONDS, "measuredSeconds": MEASURED_SECONDS,
                     "requiredRuns": 3, "routeAndBuildMustMatch": True,
                     "routeStartsMustNotOverlap": True},
        "target": first["target"],
        "source": first["source"],
        "route": first["route"],
        "workload": first["workload"],
        "runs": runs,
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("bundle", type=Path, help="directory containing run-01, run-02, and run-03")
    parser.add_argument("--output", type=Path, help="optional JSON report path; the file must not already exist")
    args = parser.parse_args(argv)
    try:
        report = build_report(args.bundle)
        encoded = json.dumps(report, indent=2, sort_keys=True) + "\n"
        if args.output:
            with args.output.open("x", encoding="utf-8") as handle:
                handle.write(encoded)
        print(encoded, end="")
    except (BundleError, OSError) as error:
        print(f"Capture bundle rejected: {error}", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
