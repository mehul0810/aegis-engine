#!/usr/bin/env python3
"""Join bounded capture events into the v1 rendered-frame and presentation ledgers."""

from __future__ import annotations

import argparse
import csv
import hashlib
import io
import json
import math
import os
from pathlib import Path
import re
import shutil
import sys
import tempfile
from typing import Any
from uuid import UUID


SCHEMA_VERSION = 1
ADAPTIVE_SCHEMA_VERSION = 2
ADAPTIVE_CAPTURE_CONTRACT_VERSION = 1
WARMUP_SECONDS = 60
MEASURED_SECONDS = 180
WINDOW_START = float(WARMUP_SECONDS)
WINDOW_END = float(WARMUP_SECONDS + MEASURED_SECONDS)
MAX_INPUT_BYTES = 64 * 1024 * 1024
MAX_LINE_BYTES = 4096
MAX_EVENTS = 200_000
# The reporter caps each CSV at 16 MiB; this row cap leaves room for fixed-width pixel digests.
MAX_ROWS = 50_000
MAX_CSV_BYTES = 16 * 1024 * 1024
MAX_JSON_NESTING_DEPTH = 16
SHA256 = re.compile(r"^[0-9a-f]{64}$", re.ASCII)
COMMIT = re.compile(r"^[0-9a-f]{40}$", re.ASCII)
TOKEN = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$", re.ASCII)
CSV_HEADERS = {
    "rendered-frames.csv": [
        "frame_id", "elapsed_seconds", "cpu_ms", "gpu_ms", "internal_width", "internal_height",
        "output_width", "output_height", "internal_pixel_sha256", "output_pixel_sha256",
    ],
    "presentations.csv": ["presentation_id", "frame_id", "presented_at_seconds"],
}
ADAPTIVE_CSV_HEADERS = {
    **CSV_HEADERS,
    "rendered-frames.csv": [
        *CSV_HEADERS["rendered-frames.csv"],
        "internal_tier_id", "transition_reason", "output_mode", "reconstruction_method", "presentation_token",
        "gpu_completed_at_route_seconds",
    ],
}
ADAPTIVE_PRESENTATION_CSV_HEADERS = [*CSV_HEADERS["presentations.csv"], "presentation_token"]
VISUAL_SAMPLE_CSV_HEADERS = [
    "sample_id", "capture_id", "frame_id", "route_frame_id_sha256", "presentation_token",
    "sampled_at_seconds", "internal_tier_id", "internal_width", "internal_height",
    "output_width", "output_height", "output_mode", "reconstruction_method",
    "internal_pixel_sha256", "output_pixel_sha256",
]
ADAPTIVE_INTERNAL_TIERS = (
    {"id": "balanced_1920x1080", "width": 1920, "height": 1080, "qualityRank": 0},
    {"id": "quality_2560x1440", "width": 2560, "height": 1440, "qualityRank": 1},
)
ADAPTIVE_SWITCHING = {"minimumTierDwellSeconds": 5.0, "maximumTierTransitions": 36,
                      "maximumVisualSamples": 2, "maximumVisualSampleDrainSeconds": 5.0}
ADAPTIVE_TRANSITION_REASONS = {"initial", "reduceInternalResolution", "restoreInternalResolution"}
CLOCK_DOMAINS = {
    "routeElapsed": "host-monotonic-seconds-from-route-start",
    "cpu": "host-monotonic-seconds-duration-source",
    "gpu": "metal-command-buffer-gpu-seconds",
    "presentation": "host-monotonic-seconds-from-route-start",
}


class ProducerError(ValueError):
    """The input cannot be safely interpreted as a frame-ledger event stream."""


def _pairs_without_duplicates(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
    result: dict[str, Any] = {}
    for key, value in pairs:
        if key in result:
            raise ProducerError("duplicate JSON object key")
        result[key] = value
    return result


def _reject_constant(value: str) -> None:
    raise ProducerError(f"invalid JSON numeric constant: {value}")


def _read_object(raw: bytes, label: str) -> dict[str, Any]:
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
                    raise ProducerError(f"{label} nesting exceeds {MAX_JSON_NESTING_DEPTH}")
            elif character in "]}":
                depth -= 1
                if depth < 0:
                    raise ProducerError(f"{label} has unbalanced JSON delimiters")
        value = json.loads(text, object_pairs_hook=_pairs_without_duplicates,
                           parse_constant=_reject_constant)
    except ProducerError:
        raise
    except (UnicodeError, RecursionError, ValueError) as error:
        raise ProducerError(f"{label} is not valid UTF-8 JSON: {error}") from error
    if not isinstance(value, dict):
        raise ProducerError(f"{label} must be a JSON object")
    pending = [value]
    while pending:
        item = pending.pop()
        if isinstance(item, str):
            try:
                item.encode("utf-8")
            except UnicodeEncodeError as error:
                raise ProducerError(f"{label} contains an invalid Unicode string") from error
        elif isinstance(item, dict):
            pending.extend(item.keys())
            pending.extend(item.values())
        elif isinstance(item, list):
            pending.extend(item)
    return value


def _keys(value: dict[str, Any], expected: set[str], label: str) -> None:
    if set(value) != expected:
        missing = sorted(expected - set(value))
        extra = sorted(set(value) - expected)
        details = []
        if missing:
            details.append("missing " + ", ".join(missing))
        if extra:
            details.append("unknown " + ", ".join(extra))
        raise ProducerError(f"{label} has " + "; ".join(details))


def _object(value: Any, label: str) -> dict[str, Any]:
    if not isinstance(value, dict):
        raise ProducerError(f"{label} must be an object")
    return value


def _string(value: Any, label: str, maximum: int = 256) -> str:
    if not isinstance(value, str) or not value:
        raise ProducerError(f"{label} must be a non-empty string of at most {maximum} UTF-8 bytes")
    try:
        encoded = value.encode("utf-8")
    except UnicodeEncodeError as error:
        raise ProducerError(f"{label} must contain valid Unicode") from error
    if len(encoded) > maximum:
        raise ProducerError(f"{label} must be a non-empty string of at most {maximum} UTF-8 bytes")
    return value


def _token(value: Any, label: str) -> str:
    text = _string(value, label, 128)
    if not TOKEN.fullmatch(text):
        raise ProducerError(f"{label} contains unsupported characters")
    return text


def _integer(value: Any, label: str, minimum: int = 0) -> int:
    if type(value) is not int or value < minimum:
        raise ProducerError(f"{label} must be an integer greater than or equal to {minimum}")
    return value


def _number(value: Any, label: str, minimum: float | None = None) -> float:
    if type(value) not in (int, float):
        raise ProducerError(f"{label} must be a finite number")
    try:
        result = float(value)
    except OverflowError as error:
        raise ProducerError(f"{label} must be a finite number") from error
    if not math.isfinite(result):
        raise ProducerError(f"{label} must be a finite number")
    if minimum is not None and result < minimum:
        raise ProducerError(f"{label} must be at least {minimum}")
    return result


def _digest(value: Any, label: str, pattern: re.Pattern[str] = SHA256) -> str:
    text = _string(value, label, 64)
    if not pattern.fullmatch(text):
        raise ProducerError(f"{label} must be a lowercase SHA-256 digest" if pattern is SHA256
                            else f"{label} must be a full lowercase Git commit")
    return text


def _validate_header(header: dict[str, Any]) -> dict[str, Any]:
    version = header.get("schemaVersion")
    expected_keys = {"kind", "schemaVersion", "evidenceScope", "hostProfile", "source",
                     "hardwareReportSha256", "routeSha256", "workloadSha256", "protocol",
                     "target", "clockDomains"}
    if type(version) is int and version == ADAPTIVE_SCHEMA_VERSION:
        expected_keys |= {"capturePolicy", "captureId"}
    _keys(header, expected_keys, "header")
    if header["kind"] != "physicalMacFrameEvents" or type(version) is not int \
            or version not in {SCHEMA_VERSION, ADAPTIVE_SCHEMA_VERSION}:
        raise ProducerError("header kind or schemaVersion is unsupported")
    scope = _string(header["evidenceScope"], "evidenceScope", 32)
    profile = _string(header["hostProfile"], "hostProfile", 32)
    if scope not in {"synthetic", "physical"}:
        raise ProducerError("evidenceScope must be synthetic or physical")
    if profile not in {"synthetic", "m1_max_32gb", "base_m1_8gb", "current_device"}:
        raise ProducerError("hostProfile is unsupported")
    if (scope == "synthetic") != (profile == "synthetic"):
        raise ProducerError("synthetic evidence must use the synthetic hostProfile")
    if version == ADAPTIVE_SCHEMA_VERSION:
        try:
            if str(UUID(_string(header["captureId"], "captureId", 36))) != header["captureId"]:
                raise ValueError
        except (ValueError, AttributeError) as error:
            raise ProducerError("captureId must be a canonical lowercase UUID") from error

    source = _object(header["source"], "source")
    _keys(source, {"commit", "buildId", "binarySha256", "toolchain"}, "source")
    source = {
        "commit": _digest(source["commit"], "source.commit", COMMIT),
        "buildId": _string(source["buildId"], "source.buildId"),
        "binarySha256": _digest(source["binarySha256"], "source.binarySha256"),
        "toolchain": _string(source["toolchain"], "source.toolchain"),
    }
    for key in ("hardwareReportSha256", "routeSha256", "workloadSha256"):
        _digest(header[key], key)

    protocol = _object(header["protocol"], "protocol")
    _keys(protocol, {"warmupSeconds", "measuredSeconds"}, "protocol")
    if (_integer(protocol["warmupSeconds"], "protocol.warmupSeconds", 1) != WARMUP_SECONDS
            or _integer(protocol["measuredSeconds"], "protocol.measuredSeconds", 1) != MEASURED_SECONDS):
        raise ProducerError("protocol must retain the 60-second warm-up and 180-second measured window")

    target = _object(header["target"], "target")
    if version == SCHEMA_VERSION:
        _keys(target, {"targetFPS", "outputMode", "internalWidth", "internalHeight",
                       "outputWidth", "outputHeight"}, "target")
        target = {
            "targetFPS": _integer(target["targetFPS"], "target.targetFPS", 1),
            "outputMode": _string(target["outputMode"], "target.outputMode", 32),
            "internalWidth": _integer(target["internalWidth"], "target.internalWidth", 1),
            "internalHeight": _integer(target["internalHeight"], "target.internalHeight", 1),
            "outputWidth": _integer(target["outputWidth"], "target.outputWidth", 1),
            "outputHeight": _integer(target["outputHeight"], "target.outputHeight", 1),
        }
        if target["outputMode"] not in {"native", "reconstructed"}:
            raise ProducerError("target.outputMode must be native or reconstructed")
        if target["targetFPS"] > 120:
            raise ProducerError("target.targetFPS exceeds the supported report range")
        if profile == "current_device" and (
                target["targetFPS"] not in {30, 60, 120} or target["outputMode"] != "native"
                or target["internalWidth"] != target["outputWidth"]
                or target["internalHeight"] != target["outputHeight"]
                or target["outputWidth"] > 3840 or target["outputHeight"] > 2160):
            raise ProducerError("current_device v1 target must use equal native pixels within 3840x2160 at 30, 60, or 120 FPS")
        if profile == "m1_max_32gb" and (target["targetFPS"] != 60 or target["outputMode"] != "native"
                or (target["internalWidth"], target["internalHeight"], target["outputWidth"], target["outputHeight"])
                != (3840, 2160, 3840, 2160)):
            raise ProducerError("m1_max_32gb v1 target must describe native 4K/60")
        if profile == "base_m1_8gb" and (target["targetFPS"] != 30 or target["outputMode"] != "reconstructed"
                or (target["outputWidth"], target["outputHeight"]) != (3840, 2160)
                or target["internalWidth"] >= target["outputWidth"]
                or target["internalHeight"] >= target["outputHeight"]):
            raise ProducerError("base_m1_8gb target must describe reconstructed 4K/30 from smaller internal pixels")
    else:
        _keys(target, {"targetFPS", "outputMode", "outputWidth", "outputHeight", "reconstructionMethod"}, "target")
        target = {
            "targetFPS": _integer(target["targetFPS"], "target.targetFPS", 1),
            "outputMode": _string(target["outputMode"], "target.outputMode", 32),
            "outputWidth": _integer(target["outputWidth"], "target.outputWidth", 1),
            "outputHeight": _integer(target["outputHeight"], "target.outputHeight", 1),
            "reconstructionMethod": _string(target["reconstructionMethod"], "target.reconstructionMethod", 128),
        }
        policy = _object(header["capturePolicy"], "capturePolicy")
        _keys(policy, {"contractVersion", "internalTiers", "minimumTierDwellSeconds", "maximumTierTransitions",
                       "maximumVisualSamples", "maximumVisualSampleDrainSeconds"},
              "capturePolicy")
        if type(policy["contractVersion"]) is not int or policy["contractVersion"] != ADAPTIVE_CAPTURE_CONTRACT_VERSION:
            raise ProducerError("capturePolicy.contractVersion is unsupported")
        tiers = policy["internalTiers"]
        if tiers != list(ADAPTIVE_INTERNAL_TIERS):
            raise ProducerError("capturePolicy.internalTiers must match the frozen adaptive M1 Max tier set")
        minimum_dwell = _number(policy["minimumTierDwellSeconds"], "capturePolicy.minimumTierDwellSeconds", 0)
        maximum_transitions = _integer(policy["maximumTierTransitions"], "capturePolicy.maximumTierTransitions", 0)
        maximum_samples = _integer(policy["maximumVisualSamples"], "capturePolicy.maximumVisualSamples", 1)
        sample_drain = _number(policy["maximumVisualSampleDrainSeconds"],
                               "capturePolicy.maximumVisualSampleDrainSeconds", 0)
        if minimum_dwell != ADAPTIVE_SWITCHING["minimumTierDwellSeconds"] or maximum_transitions != \
                ADAPTIVE_SWITCHING["maximumTierTransitions"] or maximum_samples != \
                ADAPTIVE_SWITCHING["maximumVisualSamples"] or sample_drain != \
                ADAPTIVE_SWITCHING["maximumVisualSampleDrainSeconds"]:
            raise ProducerError("capturePolicy dwell, transition, and visual-sample bounds must match the frozen adaptive contract")
        if (target["targetFPS"], target["outputMode"], target["outputWidth"], target["outputHeight"]) != \
                (60, "reconstructed", 3840, 2160):
            raise ProducerError("adaptive M1 Max target must describe reconstructed 4K output at 60 FPS")
        if profile not in {"m1_max_32gb", "synthetic"}:
            raise ProducerError("adaptive capture supports only the M1 Max or synthetic host profile")
    header = {**header, "target": target}

    clocks = _object(header["clockDomains"], "clockDomains")
    _keys(clocks, set(CLOCK_DOMAINS), "clockDomains")
    if clocks != CLOCK_DOMAINS:
        raise ProducerError("clockDomains must preserve the separate v1 route, CPU, GPU, and presentation clocks")
    return {**header, "source": source, "protocol": dict(protocol), "target": target, "clockDomains": dict(clocks)}


def _read_stream(path: Path) -> tuple[dict[str, Any], list[tuple[int, dict[str, Any]]], str]:
    if path.is_symlink() or not path.is_file():
        raise ProducerError("event input must be a regular file, not a symlink")
    size = path.stat().st_size
    if size <= 0 or size > MAX_INPUT_BYTES:
        raise ProducerError(f"event input size must be between 1 and {MAX_INPUT_BYTES} bytes")
    digest = hashlib.sha256()
    events: list[tuple[int, dict[str, Any]]] = []
    bytes_read = 0
    with path.open("rb") as handle:
        raw_header = handle.readline(MAX_LINE_BYTES + 2)
        bytes_read += len(raw_header)
        digest.update(raw_header)
        if len(raw_header) > MAX_LINE_BYTES:
            raise ProducerError("header line exceeds the per-line byte limit")
        header = _validate_header(_read_object(raw_header.strip(), "header"))
        for event_index in range(1, MAX_EVENTS + 2):
            raw = handle.readline(MAX_LINE_BYTES + 2)
            if not raw:
                break
            bytes_read += len(raw)
            if bytes_read > MAX_INPUT_BYTES:
                raise ProducerError(f"event input exceeds {MAX_INPUT_BYTES} bytes")
            digest.update(raw)
            if len(raw) > MAX_LINE_BYTES:
                raise ProducerError(f"event line {event_index} exceeds the per-line byte limit")
            if not raw.strip():
                raise ProducerError(f"event line {event_index} is empty")
            if len(events) >= MAX_EVENTS:
                raise ProducerError(f"event input exceeds {MAX_EVENTS} rows")
            events.append((event_index, _read_object(raw.strip(), f"event line {event_index}")))
        if handle.read(1):
            raise ProducerError(f"event input exceeds {MAX_EVENTS} rows")
    return header, events, digest.hexdigest()


def _parse_render(event: dict[str, Any], header: dict[str, Any], label: str) -> dict[str, Any]:
    expected_keys = {"type", "frameId", "routeFrameId", "presentationToken", "elapsedSeconds",
                     "cpuStartSeconds", "cpuEndSeconds", "gpuStartSeconds", "gpuEndSeconds",
                     "internalWidth", "internalHeight", "outputWidth", "outputHeight", "drawableWidth", "drawableHeight",
                     "internalPixelSha256", "outputPixelSha256"}
    if header["schemaVersion"] == ADAPTIVE_SCHEMA_VERSION:
        expected_keys |= {"internalTierId", "transitionReason", "outputMode", "reconstructionMethod",
                          "gpuCompletedAtRouteSeconds"}
    _keys(event, expected_keys, label)
    frame_id = _integer(event["frameId"], f"{label}.frameId", 1)
    route_frame_id = _token(event["routeFrameId"], f"{label}.routeFrameId")
    token = _token(event["presentationToken"], f"{label}.presentationToken")
    elapsed = _number(event["elapsedSeconds"], f"{label}.elapsedSeconds", 0)
    if not WINDOW_START <= elapsed <= WINDOW_END:
        raise ProducerError(f"{label}.elapsedSeconds is outside the measured route window")
    cpu_start = _number(event["cpuStartSeconds"], f"{label}.cpuStartSeconds", 0)
    cpu_end = _number(event["cpuEndSeconds"], f"{label}.cpuEndSeconds", 0)
    if cpu_end <= cpu_start:
        raise ProducerError(f"{label} has a non-positive CPU duration")
    cpu_ms = (cpu_end - cpu_start) * 1000.0
    if not math.isfinite(cpu_ms) or cpu_ms <= 0:
        raise ProducerError(f"{label} has a non-finite CPU duration")
    gpu_start_value = event["gpuStartSeconds"]
    gpu_end_value = event["gpuEndSeconds"]
    if (gpu_start_value is None) != (gpu_end_value is None):
        raise ProducerError(f"{label} must provide both GPU timestamps or neither")
    gpu_ms: float | None = None
    if gpu_start_value is not None:
        gpu_start = _number(gpu_start_value, f"{label}.gpuStartSeconds", 0)
        gpu_end = _number(gpu_end_value, f"{label}.gpuEndSeconds", 0)
        if gpu_start <= 0 or gpu_end <= gpu_start:
            raise ProducerError(f"{label} has an invalid GPU timestamp pair")
        gpu_ms = (gpu_end - gpu_start) * 1000.0
        if not math.isfinite(gpu_ms) or gpu_ms <= 0:
            raise ProducerError(f"{label} has a non-finite GPU duration")
    gpu_completed_at: float | None = None
    if header["schemaVersion"] == ADAPTIVE_SCHEMA_VERSION:
        value = event["gpuCompletedAtRouteSeconds"]
        if value is not None:
            gpu_completed_at = _number(value, f"{label}.gpuCompletedAtRouteSeconds", WINDOW_START)
            if gpu_completed_at > WINDOW_END + ADAPTIVE_SWITCHING["maximumVisualSampleDrainSeconds"] \
                    or gpu_completed_at < _number(event["elapsedSeconds"], f"{label}.elapsedSeconds", WINDOW_START):
                raise ProducerError(f"{label}.gpuCompletedAtRouteSeconds is outside the bounded completion window")
        if (gpu_start_value is None) != (gpu_completed_at is None):
            raise ProducerError(f"{label} must provide GPU completion route time with its GPU timing pair")
    dimensions: dict[str, int | None] = {}
    for key in ("internalWidth", "internalHeight", "outputWidth", "outputHeight", "drawableWidth", "drawableHeight"):
        value = event[key]
        dimensions[key] = None if value is None else _integer(value, f"{label}.{key}", 1)
    pixel_digests = {}
    for key in ("internalPixelSha256", "outputPixelSha256"):
        value = event[key]
        pixel_digests[key] = None if value is None else _digest(value, f"{label}.{key}")
    result = {
        "frameId": frame_id, "routeFrameId": route_frame_id, "presentationToken": token,
        "elapsedSeconds": elapsed, "cpuMs": cpu_ms, "gpuMs": gpu_ms,
        **dimensions, **pixel_digests,
    }
    if header["schemaVersion"] == ADAPTIVE_SCHEMA_VERSION:
        if pixel_digests["internalPixelSha256"] is not None or pixel_digests["outputPixelSha256"] is not None:
            raise ProducerError(f"{label} must use a separate post-completion visualSample event for pixel digests")
        tier_id = _token(event["internalTierId"], f"{label}.internalTierId")
        transition_reason = event["transitionReason"]
        if transition_reason is not None and (
                not isinstance(transition_reason, str) or transition_reason not in ADAPTIVE_TRANSITION_REASONS):
            raise ProducerError(f"{label}.transitionReason is unsupported")
        output_mode = _string(event["outputMode"], f"{label}.outputMode", 32)
        reconstruction_method = _string(event["reconstructionMethod"], f"{label}.reconstructionMethod", 128)
        if output_mode != header["target"]["outputMode"]:
            raise ProducerError(f"{label}.outputMode changed from the frozen capture target")
        if reconstruction_method != header["target"]["reconstructionMethod"]:
            raise ProducerError(f"{label}.reconstructionMethod changed from the frozen capture target")
        result.update({"internalTierId": tier_id, "transitionReason": transition_reason,
                       "outputMode": output_mode, "reconstructionMethod": reconstruction_method})
        result["gpuCompletedAtRouteSeconds"] = gpu_completed_at
    return result


def _parse_request(event: dict[str, Any], label: str) -> dict[str, Any]:
    _keys(event, {"type", "frameId", "routeFrameId", "presentationToken", "elapsedSeconds",
                  "drawableWidth", "drawableHeight"}, label)
    elapsed = _number(event["elapsedSeconds"], f"{label}.elapsedSeconds", WINDOW_START)
    if elapsed > WINDOW_END:
        raise ProducerError(f"{label}.elapsedSeconds is outside the measured route window")
    return {
        "frameId": _integer(event["frameId"], f"{label}.frameId", 1),
        "routeFrameId": _token(event["routeFrameId"], f"{label}.routeFrameId"),
        "presentationToken": _token(event["presentationToken"], f"{label}.presentationToken"),
        "elapsedSeconds": elapsed,
        "drawableWidth": _integer(event["drawableWidth"], f"{label}.drawableWidth", 1),
        "drawableHeight": _integer(event["drawableHeight"], f"{label}.drawableHeight", 1),
    }


def _parse_summary(event: dict[str, Any], header: dict[str, Any]) -> dict[str, Any]:
    keys = {"type", "acceptedSubmissions", "renderedFrames", "presentationRequests", "callbacksReceived",
            "excludedSubmissions", "invalidTimestamps", "invalidPairs", "segmentBreaks", "offscreenSamples"}
    if header["schemaVersion"] == ADAPTIVE_SCHEMA_VERSION:
        keys |= {"visualSamplesRecorded", "visualSampleDrainSeconds"}
    _keys(event, keys, "terminal summary")
    if event["type"] != "summary":
        raise ProducerError("terminal event must be a summary")
    result = {key: _integer(event[key], f"summary.{key}") for key in keys - {"type", "visualSampleDrainSeconds"}}
    if header["schemaVersion"] == ADAPTIVE_SCHEMA_VERSION:
        result["visualSampleDrainSeconds"] = _number(event["visualSampleDrainSeconds"],
                                                     "summary.visualSampleDrainSeconds", 0)
    return result


def _parse_visual_sample(event: dict[str, Any], label: str) -> dict[str, Any]:
    keys = {"type", "captureId", "sampleId", "frameId", "routeFrameId", "presentationToken",
            "sampledAtSeconds", "internalWidth", "internalHeight", "outputWidth", "outputHeight",
            "internalPixelSha256", "outputPixelSha256"}
    _keys(event, keys, label)
    try:
        capture_id = str(UUID(_string(event["captureId"], f"{label}.captureId", 36)))
    except (ValueError, AttributeError) as error:
        raise ProducerError(f"{label}.captureId must be a canonical UUID") from error
    if capture_id != event["captureId"]:
        raise ProducerError(f"{label}.captureId must be canonical lowercase")
    return {
        "captureId": capture_id,
        "sampleId": _token(event["sampleId"], f"{label}.sampleId"),
        "frameId": _integer(event["frameId"], f"{label}.frameId", 1),
        "routeFrameId": _token(event["routeFrameId"], f"{label}.routeFrameId"),
        "presentationToken": _token(event["presentationToken"], f"{label}.presentationToken"),
        "sampledAtSeconds": _number(event["sampledAtSeconds"], f"{label}.sampledAtSeconds", WINDOW_START),
        "internalWidth": _integer(event["internalWidth"], f"{label}.internalWidth", 1),
        "internalHeight": _integer(event["internalHeight"], f"{label}.internalHeight", 1),
        "outputWidth": _integer(event["outputWidth"], f"{label}.outputWidth", 1),
        "outputHeight": _integer(event["outputHeight"], f"{label}.outputHeight", 1),
        "internalPixelSha256": _digest(event["internalPixelSha256"], f"{label}.internalPixelSha256"),
        "outputPixelSha256": _digest(event["outputPixelSha256"], f"{label}.outputPixelSha256"),
    }


def _parse_callback(event: dict[str, Any], label: str) -> dict[str, Any]:
    _keys(event, {"type", "callbackId", "presentationToken", "observedIndex", "presentedAtSeconds"}, label)
    timestamp = _number(event["presentedAtSeconds"], f"{label}.presentedAtSeconds", 0)
    if not WINDOW_START <= timestamp <= WINDOW_END:
        raise ProducerError(f"{label}.presentedAtSeconds is outside the measured route window")
    return {
        "callbackId": _token(event["callbackId"], f"{label}.callbackId"),
        "presentationToken": _token(event["presentationToken"], f"{label}.presentationToken"),
        "observedIndex": _integer(event["observedIndex"], f"{label}.observedIndex", 1),
        "presentedAtSeconds": timestamp,
    }


def _number_text(value: float | None) -> str:
    return "" if value is None else format(value, ".17g")


def _csv_text(headers: list[str], rows: list[list[object]]) -> bytes:
    buffer = io.StringIO(newline="")
    writer = csv.writer(buffer, lineterminator="\n")
    writer.writerow(headers)
    writer.writerows(rows)
    return buffer.getvalue().encode("utf-8")


def _write_new(path: Path, content: bytes) -> None:
    with path.open("xb") as handle:
        handle.write(content)
        handle.flush()
        os.fsync(handle.fileno())


def produce(event_path: Path, output_path: Path) -> dict[str, Any]:
    header, raw_events, input_sha = _read_stream(event_path)
    if output_path.exists() or output_path.is_symlink():
        raise ProducerError("output directory already exists; refusing to overwrite capture evidence")
    output_path.parent.mkdir(parents=True, exist_ok=True)

    summaries = [(index, event) for index, event in raw_events if event.get("type") == "summary"]
    if len(summaries) != 1:
        raise ProducerError("event stream must contain one terminal recorder summary")
    summary_index, summary_event = summaries[0]
    if summary_index != len(raw_events):
        raise ProducerError("terminal recorder summary must be the last event")
    summary = _parse_summary(summary_event, header)

    renders: list[dict[str, Any]] = []
    repeats: list[dict[str, Any]] = []
    callbacks: list[dict[str, Any]] = []
    visual_samples: list[dict[str, Any]] = []
    for event_index, event in raw_events:
        kind = event.get("type")
        label = f"event line {event_index}"
        if kind == "summary":
            continue
        if kind == "render":
            renders.append(_parse_render(event, header, label))
        elif kind == "repeat":
            repeats.append(_parse_request(event, label))
        elif kind == "presented":
            callbacks.append(_parse_callback(event, label))
        elif kind == "visualSample" and header["schemaVersion"] == ADAPTIVE_SCHEMA_VERSION:
            visual_samples.append(_parse_visual_sample(event, label))
        else:
            raise ProducerError(f"{label}.type is unsupported for this capture schema")
    if len(renders) > MAX_ROWS or len(repeats) + len(renders) > MAX_ROWS:
        raise ProducerError(f"presentation requests or rendered frames exceed {MAX_ROWS} rows")
    if len(callbacks) > MAX_ROWS:
        raise ProducerError(f"presentation callbacks exceed {MAX_ROWS} rows")
    if header["schemaVersion"] == ADAPTIVE_SCHEMA_VERSION and len(visual_samples) > \
            header["capturePolicy"]["maximumVisualSamples"]:
        raise ProducerError("visual sample count exceeds the frozen adaptive bound")
    if not renders:
        raise ProducerError("event stream contains no fresh rendered frames")

    diagnostics: dict[str, int] = {}

    def note(code: str, count: int = 1) -> None:
        if count > 0:
            diagnostics[code] = diagnostics.get(code, 0) + count

    observed_counts = {
        "acceptedSubmissions": len(renders) + len(repeats),
        "renderedFrames": len(renders),
        "presentationRequests": len(renders) + len(repeats),
        "callbacksReceived": len(callbacks),
    }
    for key, actual in observed_counts.items():
        if summary[key] != actual:
            note("terminal_summary_" + key.lower() + "_mismatch")
    for key in ("excludedSubmissions", "invalidTimestamps", "invalidPairs", "segmentBreaks"):
        if summary[key] != 0:
            note("terminal_summary_" + key.lower() + "_nonzero", summary[key])
    if header["schemaVersion"] == ADAPTIVE_SCHEMA_VERSION:
        if summary["visualSamplesRecorded"] != len(visual_samples):
            note("terminal_summary_visualsamplesrecorded_mismatch")
        if summary["visualSampleDrainSeconds"] != \
                header["capturePolicy"]["maximumVisualSampleDrainSeconds"]:
            note("terminal_summary_visualsampledrainseconds_mismatch")

    renders.sort(key=lambda item: item["frameId"])
    frame_map: dict[int, dict[str, Any]] = {}
    if [item["frameId"] for item in renders] != list(range(1, len(renders) + 1)):
        note("render_frame_ids_not_contiguous")
    previous_elapsed = None
    previous_tier: dict[str, Any] | None = None
    last_transition_elapsed: float | None = None
    tier_transitions = 0
    policy_tiers = {tier["id"]: tier for tier in header.get("capturePolicy", {}).get("internalTiers", [])}
    for frame in renders:
        frame_id = frame["frameId"]
        if frame_id in frame_map:
            note("duplicate_render_frame_ids")
            continue
        frame_map[frame_id] = frame
        if previous_elapsed is not None and frame["elapsedSeconds"] <= previous_elapsed:
            note("render_timestamps_not_strictly_increasing")
        previous_elapsed = frame["elapsedSeconds"]
        actual_dimensions = tuple(frame[key] for key in
                                  ("internalWidth", "internalHeight", "outputWidth", "outputHeight"))
        drawable_dimensions = (frame["drawableWidth"], frame["drawableHeight"])
        if header["schemaVersion"] == SCHEMA_VERSION:
            expected_dimensions = tuple(header["target"][key] for key in
                                        ("internalWidth", "internalHeight", "outputWidth", "outputHeight"))
            if None in actual_dimensions or actual_dimensions != expected_dimensions:
                note("render_dimensions_missing_or_mismatched")
            if drawable_dimensions != (header["target"]["outputWidth"], header["target"]["outputHeight"]):
                note("render_drawable_dimensions_missing_or_mismatched")
        else:
            tier = policy_tiers.get(frame["internalTierId"])
            if tier is None:
                raise ProducerError(f"render frame {frame_id} uses an undeclared internal tier")
            if actual_dimensions[:2] != (tier["width"], tier["height"]):
                raise ProducerError(f"render frame {frame_id} internal dimensions do not match its declared tier")
            output_dimensions = (header["target"]["outputWidth"], header["target"]["outputHeight"])
            if actual_dimensions[2:] != output_dimensions or drawable_dimensions != output_dimensions:
                raise ProducerError(f"render frame {frame_id} changed the fixed 3840x2160 output extent")
            reason = frame["transitionReason"]
            if previous_tier is None:
                if reason != "initial":
                    raise ProducerError("the first adaptive render must declare transitionReason initial")
                last_transition_elapsed = frame["elapsedSeconds"]
            elif tier["id"] == previous_tier["id"]:
                if reason is not None:
                    raise ProducerError("transitionReason must be null when the internal tier does not change")
            else:
                expected_reason = "reduceInternalResolution" if tier["qualityRank"] < previous_tier["qualityRank"] \
                    else "restoreInternalResolution"
                if reason != expected_reason:
                    raise ProducerError("adaptive tier change has an incorrect transitionReason")
                if last_transition_elapsed is not None and frame["elapsedSeconds"] - last_transition_elapsed < \
                        ADAPTIVE_SWITCHING["minimumTierDwellSeconds"]:
                    raise ProducerError("adaptive tier changes violate the minimum five-second dwell")
                tier_transitions += 1
                if tier_transitions > ADAPTIVE_SWITCHING["maximumTierTransitions"]:
                    raise ProducerError("adaptive tier changes exceed the frozen transition limit")
                last_transition_elapsed = frame["elapsedSeconds"]
            previous_tier = tier
        if header["schemaVersion"] == SCHEMA_VERSION and (
                frame["internalPixelSha256"] is None or frame["outputPixelSha256"] is None):
            note("render_pixel_digests_missing")
        if frame["gpuMs"] is None:
            note("gpu_timing_missing")
    if renders[0]["elapsedSeconds"] > WINDOW_START + 1 or renders[-1]["elapsedSeconds"] < WINDOW_END - 1:
        note("render_stream_does_not_cover_measured_window")

    requests: dict[str, dict[str, Any]] = {}
    for request in [*renders, *repeats]:
        token = request["presentationToken"]
        if token in requests:
            note("duplicate_presentation_tokens")
            continue
        frame = frame_map.get(request["frameId"])
        if frame is None:
            note("presentation_request_references_unknown_frame")
            continue
        if frame["routeFrameId"] != request["routeFrameId"]:
            note("presentation_route_frame_identity_mismatch")
        if (request["drawableWidth"], request["drawableHeight"]) != (
                header["target"]["outputWidth"], header["target"]["outputHeight"]):
            note("presentation_drawable_dimensions_missing_or_mismatched")
        if request["elapsedSeconds"] < frame["elapsedSeconds"]:
            note("presentation_request_precedes_render")
        requests[token] = request

    callbacks.sort(key=lambda item: (item["observedIndex"], item["callbackId"], item["presentationToken"]))
    callback_ids: set[str] = set()
    observed_indices: set[int] = set()
    callback_by_token: dict[str, dict[str, Any]] = {}
    for callback in callbacks:
        if callback["callbackId"] in callback_ids:
            note("duplicate_callback_ids")
            continue
        callback_ids.add(callback["callbackId"])
        if callback["observedIndex"] in observed_indices:
            note("duplicate_callback_observed_indices")
        observed_indices.add(callback["observedIndex"])
        token = callback["presentationToken"]
        if token not in requests:
            note("callbacks_without_presentation_request")
            continue
        if token in callback_by_token:
            note("duplicate_callbacks_for_presentation_token")
            continue
        callback_by_token[token] = callback
    if observed_indices and observed_indices != set(range(1, len(observed_indices) + 1)):
        note("callback_observed_indices_not_contiguous")
    missing_callbacks = len(set(requests) - set(callback_by_token))
    note("missing_callbacks", missing_callbacks)

    callbacks_by_arrival = sorted(callback_by_token.values(), key=lambda item: item["observedIndex"])
    callback_order_disorder = sum(
        right["presentedAtSeconds"] < left["presentedAtSeconds"]
        for left, right in zip(callbacks_by_arrival, callbacks_by_arrival[1:])
    )
    output_callbacks = sorted(callback_by_token.items(), key=lambda pair: (
        pair[1]["presentedAtSeconds"], pair[0]
    ))
    previous_presented_at = None
    for token, callback in output_callbacks:
        request = requests[token]
        frame = frame_map.get(request["frameId"])
        if frame is not None and callback["presentedAtSeconds"] < request["elapsedSeconds"]:
            note("presentation_callback_precedes_request")
        if frame is not None and callback["presentedAtSeconds"] < frame["elapsedSeconds"]:
            note("presentation_callback_precedes_render")
        if previous_presented_at is not None and callback["presentedAtSeconds"] <= previous_presented_at:
            note("presentation_timestamps_not_strictly_increasing")
        previous_presented_at = callback["presentedAtSeconds"]
    if output_callbacks and (output_callbacks[0][1]["presentedAtSeconds"] > WINDOW_START + 1
            or output_callbacks[-1][1]["presentedAtSeconds"] < WINDOW_END - 1):
        note("presentation_stream_does_not_cover_measured_window")
    if len(callback_by_token) < 2:
        note("fewer_than_two_presentations")

    valid_sample_tiers: set[str] = set()
    if header["schemaVersion"] == ADAPTIVE_SCHEMA_VERSION:
        sample_ids: set[str] = set()
        sample_frames: set[int] = set()
        for sample in visual_samples:
            frame_id = sample["frameId"]
            frame = frame_map.get(frame_id)
            callback = callback_by_token.get(sample["presentationToken"])
            tier_id = frame.get("internalTierId") if frame else None
            tier = policy_tiers.get(tier_id)
            invalid_identity = (
                sample["captureId"] != header["captureId"] or frame is None
                or sample["routeFrameId"] != frame["routeFrameId"]
                or sample["presentationToken"] != frame["presentationToken"]
                or callback is None or tier is None
                or (sample["internalWidth"], sample["internalHeight"])
                    != (frame["internalWidth"], frame["internalHeight"])
                or (sample["internalWidth"], sample["internalHeight"])
                    != (tier["width"], tier["height"])
                or (sample["outputWidth"], sample["outputHeight"])
                    != (header["target"]["outputWidth"], header["target"]["outputHeight"])
                or sample["outputWidth"] != frame["outputWidth"]
                or sample["outputHeight"] != frame["outputHeight"]
            )
            if invalid_identity:
                note("visual_sample_frame_or_extent_mismatch")
                continue
            if sample["sampleId"] in sample_ids:
                note("duplicate_visual_sample_ids")
                continue
            if frame_id in sample_frames:
                note("duplicate_visual_samples_for_frame")
                continue
            if tier_id in valid_sample_tiers:
                note("duplicate_visual_samples_for_tier")
                continue
            if sample["sampledAtSeconds"] > WINDOW_END + header["capturePolicy"]["maximumVisualSampleDrainSeconds"]:
                note("visual_sample_exceeds_bounded_drain")
                continue
            if sample["sampledAtSeconds"] < max(frame["elapsedSeconds"], callback["presentedAtSeconds"]):
                note("visual_sample_precedes_frame_presentation")
                continue
            gpu_completed_at = frame["gpuCompletedAtRouteSeconds"]
            if frame["gpuMs"] is None or gpu_completed_at is None:
                note("visual_sample_gpu_completion_missing")
                continue
            if sample["sampledAtSeconds"] < gpu_completed_at:
                note("visual_sample_precedes_gpu_completion")
                continue
            sample_ids.add(sample["sampleId"])
            sample_frames.add(frame_id)
            valid_sample_tiers.add(tier_id)
        presented_tiers = {
            frame["internalTierId"] for frame in renders
            if frame["presentationToken"] in callback_by_token
        }
        note("visual_sample_missing_for_presented_tier", len(presented_tiers - valid_sample_tiers))
        note("visual_sample_unmatched_tier", len(valid_sample_tiers - presented_tiers))

    frame_rows = []
    for frame in renders:
        row = [
            frame["frameId"], _number_text(frame["elapsedSeconds"]), _number_text(frame["cpuMs"]),
            _number_text(frame["gpuMs"]), *("" if frame[key] is None else frame[key] for key in
                ("internalWidth", "internalHeight", "outputWidth", "outputHeight")),
            frame["internalPixelSha256"] or "", frame["outputPixelSha256"] or "",
        ]
        if header["schemaVersion"] == ADAPTIVE_SCHEMA_VERSION:
            row.extend([frame["internalTierId"], frame["transitionReason"] or "",
                        frame["outputMode"], frame["reconstructionMethod"], frame["presentationToken"],
                        _number_text(frame["gpuCompletedAtRouteSeconds"])])
        frame_rows.append(row)
    presentation_rows = []
    route_identity_rows = []
    presentation_frame_ids: list[int] = []
    for frame in renders:
        route_digest = hashlib.sha256(frame["routeFrameId"].encode("utf-8")).hexdigest()
        route_identity_rows.append(["render", frame["frameId"], frame["frameId"], route_digest])
    for presentation_id, (token, callback) in enumerate(output_callbacks, start=1):
        request = requests.get(token)
        if request is None:
            continue
        presentation_row = [presentation_id, request["frameId"], _number_text(callback["presentedAtSeconds"])]
        if header["schemaVersion"] == ADAPTIVE_SCHEMA_VERSION:
            presentation_row.append(token)
        presentation_rows.append(presentation_row)
        presentation_frame_ids.append(request["frameId"])
        route_digest = hashlib.sha256(request["routeFrameId"].encode("utf-8")).hexdigest()
        route_identity_rows.append(["presentation", presentation_id, request["frameId"], route_digest])
    repeated_presentations = sum(a == b for a, b in zip(presentation_frame_ids, presentation_frame_ids[1:]))
    if any(right < left for left, right in zip(presentation_frame_ids, presentation_frame_ids[1:])):
        note("presented_frame_ids_move_backwards")

    csv_headers = ADAPTIVE_CSV_HEADERS if header["schemaVersion"] == ADAPTIVE_SCHEMA_VERSION else CSV_HEADERS
    frame_csv = _csv_text(csv_headers["rendered-frames.csv"], frame_rows)
    presentation_csv = _csv_text(
        ADAPTIVE_PRESENTATION_CSV_HEADERS if header["schemaVersion"] == ADAPTIVE_SCHEMA_VERSION
        else CSV_HEADERS["presentations.csv"], presentation_rows
    )
    route_identity_csv = _csv_text(
        ["record_type", "record_id", "frame_id", "route_frame_id_sha256"], route_identity_rows
    )
    visual_sample_csv: bytes | None = None
    if header["schemaVersion"] == ADAPTIVE_SCHEMA_VERSION:
        sample_rows = []
        for sample in sorted(visual_samples, key=lambda item: (item["frameId"], item["sampleId"])):
            frame = frame_map.get(sample["frameId"])
            sample_rows.append([
                sample["sampleId"], sample["captureId"], sample["frameId"],
                hashlib.sha256(sample["routeFrameId"].encode("utf-8")).hexdigest(),
                sample["presentationToken"], _number_text(sample["sampledAtSeconds"]),
                frame["internalTierId"] if frame else "", sample["internalWidth"], sample["internalHeight"],
                sample["outputWidth"], sample["outputHeight"],
                frame["outputMode"] if frame else "", frame["reconstructionMethod"] if frame else "",
                sample["internalPixelSha256"], sample["outputPixelSha256"],
            ])
        visual_sample_csv = _csv_text(VISUAL_SAMPLE_CSV_HEADERS, sample_rows)
    output_csvs = [frame_csv, presentation_csv, route_identity_csv]
    if visual_sample_csv is not None:
        output_csvs.append(visual_sample_csv)
    if max(map(len, output_csvs)) > MAX_CSV_BYTES:
        raise ProducerError(f"an output CSV exceeds {MAX_CSV_BYTES} bytes")
    complete = not diagnostics
    evidence = {
        "schemaVersion": header["schemaVersion"],
        "inputSha256": input_sha,
        "evidenceScope": header["evidenceScope"],
        "hostProfile": header["hostProfile"],
        "source": header["source"],
        "hardwareReportSha256": header["hardwareReportSha256"],
        "routeSha256": header["routeSha256"],
        "workloadSha256": header["workloadSha256"],
        "protocol": header["protocol"],
        "target": header["target"],
        "clockDomains": header["clockDomains"],
        "window": {"startSeconds": WINDOW_START, "endSeconds": WINDOW_END},
        "counts": {
            "acceptedSubmissions": summary["acceptedSubmissions"],
            "excludedSubmissions": summary["excludedSubmissions"],
            "invalidTimestamps": summary["invalidTimestamps"],
            "invalidPairs": summary["invalidPairs"],
            "segmentBreaks": summary["segmentBreaks"],
            "offscreenSamples": summary["offscreenSamples"],
            "renderedFrames": len(frame_rows),
            "presentationRequests": len(requests),
            "callbacksReceived": len(callbacks),
            "callbacksJoined": len(callback_by_token),
            "callbacksMissing": missing_callbacks,
            "callbackReceiptOrderDisorderCount": callback_order_disorder,
            "presentations": len(presentation_rows),
            "repeatedFramePresentations": repeated_presentations,
        },
        "diagnostics": [{"code": code, "count": count} for code, count in sorted(diagnostics.items())],
        "captureEvidenceComplete": complete,
        "performanceTargets": "unverified",
        "outputSha256": {
            "renderedFrames": hashlib.sha256(frame_csv).hexdigest(),
            "presentations": hashlib.sha256(presentation_csv).hexdigest(),
            "routeFrameIdentities": hashlib.sha256(route_identity_csv).hexdigest(),
        },
    }
    if header["schemaVersion"] == ADAPTIVE_SCHEMA_VERSION:
        evidence["captureId"] = header["captureId"]
        evidence["capturePolicy"] = header["capturePolicy"]
        evidence["counts"]["visualSamples"] = len(visual_samples)
        evidence["outputSha256"]["visualSamples"] = hashlib.sha256(visual_sample_csv or b"").hexdigest()
        evidence["tierUsage"] = {
            tier_id: {
                "renderedFrames": sum(frame["internalTierId"] == tier_id for frame in renders),
                "distinctPresentedFrames": len({
                    request["frameId"] for request in requests.values()
                    if request["frameId"] in frame_map and frame_map[request["frameId"]]["internalTierId"] == tier_id
                    and request["presentationToken"] in callback_by_token
                }),
                "presentedFreshFrameFPS": len({
                    request["frameId"] for request in requests.values()
                    if request["frameId"] in frame_map and frame_map[request["frameId"]]["internalTierId"] == tier_id
                    and request["presentationToken"] in callback_by_token
                }) / (WINDOW_END - WINDOW_START),
                "transitionsIntoTier": sum(frame["internalTierId"] == tier_id and frame["transitionReason"] is not None
                                            and frame["transitionReason"] != "initial" for frame in renders),
            }
            for tier_id in policy_tiers
        }
    evidence_bytes = (json.dumps(evidence, sort_keys=True, separators=(",", ":"), ensure_ascii=False) + "\n").encode("utf-8")

    staging_path = Path(tempfile.mkdtemp(prefix=f".{output_path.name}.staging-", dir=output_path.parent))
    try:
        _write_new(staging_path / "rendered-frames.csv", frame_csv)
        _write_new(staging_path / "presentations.csv", presentation_csv)
        _write_new(staging_path / "route-frame-identities.csv", route_identity_csv)
        if visual_sample_csv is not None:
            _write_new(staging_path / "visual-samples.csv", visual_sample_csv)
        _write_new(staging_path / "producer-evidence.json", evidence_bytes)
        output_path.mkdir(mode=0o700)
        try:
            os.rename(staging_path, output_path)
        except OSError:
            try:
                output_path.rmdir()
            except OSError:
                pass
            raise
    finally:
        if staging_path.exists():
            shutil.rmtree(staging_path)
    return evidence


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("events", type=Path, help="bounded v1 capture event JSONL")
    parser.add_argument("output", type=Path, help="new output directory; existing paths are refused")
    args = parser.parse_args(argv)
    try:
        evidence = produce(args.events, args.output)
    except (OSError, ProducerError) as error:
        print(f"capture ledger error: {error}", file=sys.stderr)
        return 2
    if not evidence["captureEvidenceComplete"]:
        print("capture ledger is incomplete; performance targets remain unverified", file=sys.stderr)
        return 2
    print("capture ledgers produced; performance targets remain unverified")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
