#!/usr/bin/env python3
"""Validate the machine-readable AEGIS capability registry (stdlib only)."""

from __future__ import annotations

import argparse
import hashlib
import json
import math
import os
import re
import stat
import sys
from datetime import datetime
from pathlib import Path, PurePosixPath
from typing import Any

ROOT = Path(__file__).resolve().parents[1]
INDEX = Path("Documentation/development/capability-index.json")
REGISTRY = ROOT / INDEX
MAX_REGISTRY_BYTES = 256 * 1024
MAX_RECORD_BYTES = 64 * 1024
MAX_RECORD_TOTAL_BYTES = 2 * 1024 * 1024
MAX_JSON_NESTING_DEPTH = 64
EVIDENCE_INDEX = "Documentation/development/evidence-index.json"
MAX_CAPABILITIES = 128
MAX_EVIDENCE_PATHS = 16
MAX_ROADMAP_ITEMS = 64
MATURITY_LEVELS = {
    0: "planned",
    1: "experimental",
    2: "integrated",
    3: "production_validated",
    4: "release_ready",
}
ID_PATTERN = re.compile(r"^[a-z0-9]+(?:[._-][a-z0-9]+)*$")
COMMIT_PATTERN = re.compile(r"^[0-9a-f]{40}$", re.ASCII)
SHA256_PATTERN = re.compile(r"^[0-9a-f]{64}$", re.ASCII)
MAX_QUALIFICATION_TIERS = 8
MAX_QUALIFICATION_GATES = 32
MAX_QUALIFICATION_MEASUREMENTS = 32
MAX_QUALIFICATION_CHECKS = 16
MAX_QUALIFICATION_EXCLUSIONS = 16
MAX_QUALIFICATION_EVIDENCE = 24
MAX_QUALIFICATION_EVIDENCE_FILE_BYTES = 1024 * 1024
MAX_QUALIFICATION_EVIDENCE_FILES = 32
MAX_QUALIFICATION_EVIDENCE_TOTAL_BYTES = 16 * 1024 * 1024
MAX_QUALIFICATION_INTEGER = (1 << 63) - 1


def _is_nonempty_string(value: Any, maximum: int = 2048) -> bool:
    return isinstance(value, str) and 0 < len(value.strip()) <= maximum


def _pairs_without_duplicate_keys(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
    result: dict[str, Any] = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f"duplicate JSON key: {key}")
        result[key] = value
    return result


def _reject_json_constant(value: str) -> None:
    raise ValueError(f"invalid JSON numeric constant: {value}")


def _canonical_sha256(value: Any) -> str:
    encoded = json.dumps(value, ensure_ascii=False, allow_nan=False, sort_keys=True,
                         separators=(",", ":")).encode("utf-8")
    return hashlib.sha256(encoded).hexdigest()


def _exceeds_json_nesting_depth(text: str) -> bool:
    """Bound container nesting before json.loads, independent of Python's recursion limit."""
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
                return True
        elif character in "]}":
            depth -= 1
    return False


def _validate_evidence(paths: Any, root: Path, location: str, errors: list[str]) -> None:
    if not isinstance(paths, list) or not paths or len(paths) > MAX_EVIDENCE_PATHS:
        errors.append(f"{location}: evidence must contain 1..{MAX_EVIDENCE_PATHS} paths")
        return
    for item in paths:
        if not isinstance(item, str) or not item or len(item) > 256:
            errors.append(f"{location}: evidence path must be a short repository-relative string")
            continue
        rel = PurePosixPath(item)
        if rel.is_absolute() or any(part in {"", ".", ".."} for part in rel.parts):
            errors.append(f"{location}: evidence path escapes repository: {item}")
            continue
        candidate = root.joinpath(*rel.parts)
        try:
            resolved = candidate.resolve(strict=True)
            resolved.relative_to(root.resolve())
        except (FileNotFoundError, OSError, ValueError):
            errors.append(f"{location}: evidence file is missing or outside the repository: {item}")
            continue
        if not resolved.is_file():
            errors.append(f"{location}: evidence must reference a file: {item}")


def _qualification_object(value: Any, location: str, errors: list[str]) -> dict[str, Any] | None:
    if not isinstance(value, dict):
        errors.append(f"{location}: expected a qualification object")
        return None
    return value


def _qualification_fields(value: dict[str, Any], required: set[str], allowed: set[str],
                          location: str, errors: list[str]) -> None:
    for field in sorted(required - value.keys()):
        errors.append(f"{location}.{field}: required field is missing")
    for field in sorted(value.keys() - allowed):
        errors.append(f"{location}.{field}: unsupported field")


def _qualification_string(value: Any, location: str, errors: list[str], maximum: int = 256) -> str | None:
    if not _is_nonempty_string(value, maximum):
        errors.append(f"{location}: expected a non-empty string of at most {maximum} characters")
        return None
    return value


def _parse_qualification_utc_timestamp(value: Any) -> datetime | None:
    if not isinstance(value, str) or not re.fullmatch(
            r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]{1,6})?Z",
            value, re.ASCII):
        return None
    try:
        return datetime.fromisoformat(value[:-1] + "+00:00")
    except ValueError:
        return None


def _qualification_utc_timestamp(value: Any, location: str, errors: list[str]) -> datetime | None:
    parsed = _parse_qualification_utc_timestamp(value)
    if parsed is None:
        errors.append(f"{location}: expected a valid ISO-8601 UTC timestamp")
    return parsed


def _qualification_identifier(value: Any, location: str, errors: list[str]) -> str | None:
    text = _qualification_string(value, location, errors, 128)
    if text is not None and not ID_PATTERN.fullmatch(text):
        errors.append(f"{location}: expected a lower-case stable identifier")
        return None
    return text


def _qualification_digest(value: Any, location: str, errors: list[str], pattern: re.Pattern[str] = SHA256_PATTERN) -> str | None:
    if not isinstance(value, str) or not pattern.fullmatch(value):
        expected = "40 lowercase hexadecimal characters" if pattern is COMMIT_PATTERN else "a lowercase SHA-256 digest"
        errors.append(f"{location}: expected {expected}")
        return None
    return value


def _qualification_integer(value: Any, location: str, errors: list[str], minimum: int = 1,
                           maximum: int = MAX_QUALIFICATION_INTEGER) -> int | None:
    if type(value) is not int or not minimum <= value <= maximum:
        errors.append(f"{location}: expected an integer from {minimum} through {maximum}")
        return None
    return value


def _qualification_number(value: Any, location: str, errors: list[str], minimum: float | None = None,
                          maximum: float | None = None) -> float | None:
    valid = not isinstance(value, bool) and isinstance(value, (int, float))
    try:
        finite = valid and math.isfinite(value)
    except (OverflowError, TypeError, ValueError):
        finite = False
    if not finite or (minimum is not None and value < minimum) or (maximum is not None and value > maximum):
        bounds = "a finite number"
        if minimum is not None or maximum is not None:
            bounds += f" from {minimum if minimum is not None else '-infinity'} through {maximum if maximum is not None else 'infinity'}"
        errors.append(f"{location}: expected {bounds}")
        return None
    return float(value)


def _qualification_array(value: Any, location: str, errors: list[str], minimum: int,
                         maximum: int) -> list[Any] | None:
    if not isinstance(value, list) or not minimum <= len(value) <= maximum:
        errors.append(f"{location}: expected an array containing {minimum}..{maximum} entries")
        return None
    return value


def _validate_native_hardware_report(value: Any, location: str, errors: list[str]) -> None:
    report = _qualification_object(value, location, errors)
    if report is None:
        return
    required = {"schemaVersion", "macOSVersion", "activeLogicalCPUCount", "physicalMemoryBytes", "thermalState"}
    allowed = required | {"gpu", "display"}
    _qualification_fields(report, required, allowed, location, errors)
    version = report.get("schemaVersion")
    if type(version) is not int or version not in {1, 2}:
        errors.append(f"{location}.schemaVersion: expected NativeHardwareReport schema version 1 or 2")
    _qualification_string(report.get("macOSVersion"), f"{location}.macOSVersion", errors, 64)
    _qualification_integer(report.get("activeLogicalCPUCount"), f"{location}.activeLogicalCPUCount", errors,
                           maximum=1_048_576)
    _qualification_integer(report.get("physicalMemoryBytes"), f"{location}.physicalMemoryBytes", errors)
    thermal_state = report.get("thermalState")
    if not isinstance(thermal_state, str) or thermal_state not in {
            "nominal", "fair", "serious", "critical", "unknown"}:
        errors.append(f"{location}.thermalState: expected a NativeHardwareReport thermal state")

    if "gpu" in report and report["gpu"] is not None:
        gpu_location = f"{location}.gpu"
        gpu = _qualification_object(report["gpu"], gpu_location, errors)
        if gpu is not None:
            gpu_fields = {"name", "maximumBufferBytes", "recommendedWorkingSetBytes", "unifiedMemory",
                          "supportedFamilies", "supportsRayTracingAPI", "supportsMetalFXSpatial",
                          "supportsMetalFXTemporal"}
            gpu_allowed = gpu_fields
            if version == 2:
                gpu_allowed = gpu_fields | {"supportsMetal4Family", "supportsMetal4FXSpatial",
                                            "supportsMetal4FXTemporal"}
                for field in sorted(gpu_allowed - gpu_fields):
                    if type(gpu.get(field)) is not bool:
                        errors.append(f"{gpu_location}.{field}: expected a boolean")
                interpolation_fields = {"supportsMetalFXFrameInterpolation", "supportsMetal4FXFrameInterpolation"}
                gpu_allowed |= interpolation_fields
                for field in sorted(interpolation_fields & gpu.keys()):
                    if type(gpu[field]) is not bool:
                        errors.append(f"{gpu_location}.{field}: expected a boolean")
            _qualification_fields(gpu, gpu_fields, gpu_allowed, gpu_location, errors)
            _qualification_string(gpu.get("name"), f"{gpu_location}.name", errors, 128)
            _qualification_integer(gpu.get("maximumBufferBytes"), f"{gpu_location}.maximumBufferBytes", errors)
            _qualification_integer(gpu.get("recommendedWorkingSetBytes"),
                                   f"{gpu_location}.recommendedWorkingSetBytes", errors)
            if type(gpu.get("unifiedMemory")) is not bool:
                errors.append(f"{gpu_location}.unifiedMemory: expected a boolean")
            families = gpu.get("supportedFamilies")
            if not isinstance(families, list) or len(families) > 8:
                errors.append(f"{gpu_location}.supportedFamilies: expected an array of at most 8 families")
            else:
                for index, family in enumerate(families):
                    _qualification_string(family, f"{gpu_location}.supportedFamilies[{index}]", errors, 32)
            for field in ("supportsRayTracingAPI", "supportsMetalFXSpatial", "supportsMetalFXTemporal"):
                if type(gpu.get(field)) is not bool:
                    errors.append(f"{gpu_location}.{field}: expected a boolean")

    if "display" in report and report["display"] is not None:
        display_location = f"{location}.display"
        display = _qualification_object(report["display"], display_location, errors)
        if display is not None:
            display_fields = {"displayID", "advertisedMaximumFPS", "modeWidthPixels", "modeHeightPixels", "modeRefreshHz"}
            _qualification_fields(display, set(), display_fields, display_location, errors)
            for field in ("displayID", "advertisedMaximumFPS", "modeWidthPixels", "modeHeightPixels"):
                if field not in display:
                    continue
                item = display[field]
                maximum = 4_294_967_295 if field == "displayID" else MAX_QUALIFICATION_INTEGER
                if item is not None:
                    _qualification_integer(item, f"{display_location}.{field}", errors, maximum=maximum)
            if "modeRefreshHz" in display and display["modeRefreshHz"] is not None:
                refresh = display["modeRefreshHz"]
                _qualification_number(refresh, f"{display_location}.modeRefreshHz", errors, minimum=0.000001)


def _validate_measurements(value: Any, location: str, errors: list[str]) -> dict[str, tuple[float, str]]:
    measurements = _qualification_array(value, location, errors, 1, MAX_QUALIFICATION_MEASUREMENTS)
    if measurements is None:
        return {}
    seen: set[str] = set()
    parsed: dict[str, tuple[float, str]] = {}
    for index, item in enumerate(measurements):
        item_location = f"{location}[{index}]"
        measurement = _qualification_object(item, item_location, errors)
        if measurement is None:
            continue
        fields = {"id", "value", "unit"}
        _qualification_fields(measurement, fields, fields, item_location, errors)
        identifier = _qualification_identifier(measurement.get("id"), f"{item_location}.id", errors)
        if identifier is not None and identifier in seen:
            errors.append(f"{item_location}.id: duplicate measurement {identifier}")
        elif identifier is not None:
            seen.add(identifier)
        number = _qualification_number(measurement.get("value"), f"{item_location}.value", errors)
        unit = _qualification_string(measurement.get("unit"), f"{item_location}.unit", errors, 64)
        if identifier is not None and number is not None and unit is not None:
            parsed[identifier] = (number, unit)
    return parsed


def _validate_gate_results(value: Any, budget_gates: dict[str, dict[str, Any]],
                           measurements: dict[str, tuple[float, str]], location: str,
                           errors: list[str]) -> None:
    results = _qualification_array(value, location, errors, 1, MAX_QUALIFICATION_GATES)
    if results is None:
        return
    gate_ids = set(budget_gates)
    seen: set[str] = set()
    applicable_gate_ids: set[str] = set()
    for index, item in enumerate(results):
        item_location = f"{location}[{index}]"
        result = _qualification_object(item, item_location, errors)
        if result is None:
            continue
        gate_id = _qualification_identifier(result.get("id"), f"{item_location}.id", errors)
        status = result.get("status")
        required = {"id", "status"}
        if status == "not_applicable":
            required.add("reason")
        _qualification_fields(result, required, {"id", "status", "reason"}, item_location, errors)
        if gate_id is not None:
            if gate_id in seen:
                errors.append(f"{item_location}.id: duplicate gate result {gate_id}")
            seen.add(gate_id)
        budget_gate = budget_gates.get(gate_id) if gate_id is not None else None
        if status == "failed":
            errors.append(f"{item_location}.status: required gate {gate_id or '<unknown>'} failed")
            if gate_id is not None:
                applicable_gate_ids.add(gate_id)
        elif status == "not_applicable":
            _qualification_string(result.get("reason"), f"{item_location}.reason", errors, 512)
        elif status != "passed":
            errors.append(f"{item_location}.status: expected passed, failed, or not_applicable")
            continue
        else:
            if "reason" in result:
                errors.append(f"{item_location}.reason: only not_applicable gates may include a rationale")
            if gate_id is not None:
                applicable_gate_ids.add(gate_id)
        measured = measurements.get(gate_id) if gate_id is not None else None
        if status == "not_applicable":
            if measured is not None:
                errors.append(f"{item_location}: not_applicable gate {gate_id} must not include a measurement")
        elif budget_gate is not None:
            if measured is None:
                errors.append(f"{item_location}: gate {gate_id} requires a measured result")
            elif measured[1] != budget_gate.get("unit"):
                errors.append(f"{item_location}: measurement unit does not match the frozen budget for {gate_id}")
            else:
                threshold = budget_gate.get("threshold")
                comparison = budget_gate.get("comparison")
                meets = (measured[0] <= threshold if comparison == "lte" else
                         measured[0] >= threshold if comparison == "gte" else None)
                if meets is False and status == "passed":
                    errors.append(f"{item_location}: measured result for {gate_id} misses its frozen threshold")
                elif meets is True and status == "failed":
                    errors.append(f"{item_location}: failed result for {gate_id} contradicts its measurement")
    missing = gate_ids - seen
    unexpected = seen - gate_ids
    if missing:
        errors.append(f"{location}: missing required gate results {', '.join(sorted(missing))}")
    if unexpected:
        errors.append(f"{location}: contains gates outside the frozen budget {', '.join(sorted(unexpected))}")
    expected_measurements = applicable_gate_ids & gate_ids
    missing_measurements = expected_measurements - set(measurements)
    unexpected_measurements = set(measurements) - expected_measurements
    if missing_measurements:
        errors.append(f"{location}: missing measured results {', '.join(sorted(missing_measurements))}")
    if unexpected_measurements:
        errors.append(f"{location}: measurements do not match applicable gates {', '.join(sorted(unexpected_measurements))}")


def _validate_budget(value: Any, location: str, errors: list[str]) -> dict[str, dict[str, Any]]:
    budget = _qualification_object(value, location, errors)
    if budget is None:
        return {}
    fields = {"id", "frozen", "frozenAtUTC", "sha256", "gates"}
    _qualification_fields(budget, fields, fields, location, errors)
    _qualification_identifier(budget.get("id"), f"{location}.id", errors)
    if budget.get("frozen") is not True:
        errors.append(f"{location}.frozen: acceptance budgets must be frozen")
    _qualification_utc_timestamp(budget.get("frozenAtUTC"), f"{location}.frozenAtUTC", errors)
    digest = _qualification_digest(budget.get("sha256"), f"{location}.sha256", errors)
    values = _qualification_array(budget.get("gates"), f"{location}.gates", errors, 1,
                                  MAX_QUALIFICATION_GATES)
    gate_map: dict[str, dict[str, Any]] = {}
    if values is not None:
        for index, item in enumerate(values):
            item_location = f"{location}.gates[{index}]"
            gate = _qualification_object(item, item_location, errors)
            if gate is None:
                continue
            gate_fields = {"id", "criterion", "comparison", "threshold", "unit"}
            _qualification_fields(gate, gate_fields, gate_fields, item_location, errors)
            gate_id = _qualification_identifier(gate.get("id"), f"{item_location}.id", errors)
            criterion = _qualification_string(gate.get("criterion"), f"{item_location}.criterion", errors, 512)
            comparison = gate.get("comparison")
            if not isinstance(comparison, str) or comparison not in {"lte", "gte"}:
                errors.append(f"{item_location}.comparison: expected lte or gte")
            threshold = _qualification_number(gate.get("threshold"), f"{item_location}.threshold", errors)
            unit = _qualification_string(gate.get("unit"), f"{item_location}.unit", errors, 64)
            if gate_id is not None and gate_id in gate_map:
                errors.append(f"{location}.gates[{index}]: duplicate gate {gate_id}")
            elif (gate_id is not None and criterion is not None
                  and isinstance(comparison, str) and comparison in {"lte", "gte"}
                  and threshold is not None and unit is not None):
                gate_map[gate_id] = {"criterion": criterion, "comparison": comparison,
                                     "threshold": threshold, "unit": unit}
    if digest is not None:
        payload = {key: item for key, item in budget.items() if key != "sha256"}
        try:
            if _canonical_sha256(payload) != digest:
                errors.append(f"{location}.sha256: does not match the canonical frozen budget record")
        except (TypeError, ValueError, UnicodeError):
            errors.append(f"{location}.sha256: frozen budget record cannot be canonically encoded")
    return gate_map


def _validate_qualification_public_file(path: Any, digest: str | None, root: Path, location: str,
                                        errors: list[str], file_budget: dict[str, int]) -> None:
    text = _qualification_string(path, location, errors, 256)
    if text is None or digest is None:
        return
    parts = text.split("/")
    if text.startswith("/") or "\\" in text or any(part in {"", ".", ".."} for part in parts):
        errors.append(f"{location}: evidence path must be canonical and repository-relative")
        return
    if file_budget["count"] >= MAX_QUALIFICATION_EVIDENCE_FILES:
        errors.append(f"{location}: public evidence exceeds {MAX_QUALIFICATION_EVIDENCE_FILES} files per registry")
        return
    candidate = root.joinpath(*parts)
    try:
        current = root
        for part in parts:
            current = current / part
            if current.is_symlink():
                errors.append(f"{location}: public evidence may not use symlinks")
                return
        resolved = candidate.resolve(strict=True)
        resolved.relative_to(root.resolve(strict=True))
        if not resolved.is_file():
            errors.append(f"{location}: public evidence must reference a regular file")
            return
        size = resolved.stat().st_size
        if size > MAX_QUALIFICATION_EVIDENCE_FILE_BYTES:
            errors.append(f"{location}: public evidence exceeds {MAX_QUALIFICATION_EVIDENCE_FILE_BYTES} bytes")
            return
        if file_budget["bytes"] + size > MAX_QUALIFICATION_EVIDENCE_TOTAL_BYTES:
            errors.append(f"{location}: public evidence exceeds {MAX_QUALIFICATION_EVIDENCE_TOTAL_BYTES} total bytes per registry")
            return
        hasher = hashlib.sha256()
        read_bytes = 0
        with resolved.open("rb") as source:
            while chunk := source.read(65_536):
                read_bytes += len(chunk)
                if read_bytes > MAX_QUALIFICATION_EVIDENCE_FILE_BYTES:
                    errors.append(f"{location}: public evidence exceeds {MAX_QUALIFICATION_EVIDENCE_FILE_BYTES} bytes")
                    return
                if file_budget["bytes"] + read_bytes > MAX_QUALIFICATION_EVIDENCE_TOTAL_BYTES:
                    errors.append(f"{location}: public evidence exceeds {MAX_QUALIFICATION_EVIDENCE_TOTAL_BYTES} total bytes per registry")
                    return
                hasher.update(chunk)
        file_budget["count"] += 1
        file_budget["bytes"] += read_bytes
        if hasher.hexdigest() != digest:
            errors.append(f"{location}: public evidence SHA-256 does not match the file")
    except (FileNotFoundError, OSError, ValueError):
        errors.append(f"{location}: public evidence is missing or outside the repository")


def _validate_qualification_evidence(value: Any, root: Path, location: str, errors: list[str],
                                     file_budget: dict[str, int], engine_revision: str | None,
                                     consumer_revision: str | None, workload: dict[str, Any],
                                     runtime_evidence: dict[str, dict[str, Any]],
                                     offline_run: dict[str, Any] | None) -> None:
    evidence = _qualification_array(value, location, errors, 1, MAX_QUALIFICATION_EVIDENCE)
    if evidence is None:
        return
    roles: dict[str, list[dict[str, Any]]] = {}
    seen: set[str] = set()
    role_fields = {
        "engine_build": {"revision"},
        "consumer_build": {"revision"},
        "workload": {"revision", "workloadId", "workloadVersion"},
        "hardware_report": {"tier"},
        "runtime_run": {"tier", "capturedAtUTC", "engineRevision", "consumerRevision",
                        "workloadId", "workloadVersion", "outputMode", "resultSha256"},
        "offline_run": {"engineRevision", "consumerRevision", "workloadId", "workloadVersion",
                        "startedAtUTC", "completedAtUTC", "resultSha256"},
        "additional": set(),
    }
    for index, item in enumerate(evidence):
        item_location = f"{location}[{index}]"
        record = _qualification_object(item, item_location, errors)
        if record is None:
            continue
        role = record.get("role")
        kind = record.get("kind")
        fields = {"id", "role", "kind", "summary", "sha256"}
        if isinstance(role, str) and role in role_fields:
            fields |= role_fields[role]
        if kind == "public_file":
            fields.add("path")
        _qualification_fields(record, fields, fields, item_location, errors)
        identifier = _qualification_identifier(record.get("id"), f"{item_location}.id", errors)
        if identifier is not None and identifier in seen:
            errors.append(f"{item_location}.id: duplicate evidence identifier {identifier}")
        elif identifier is not None:
            seen.add(identifier)
        if not isinstance(role, str) or role not in role_fields:
            errors.append(f"{item_location}.role: unsupported evidence role")
        if not isinstance(kind, str) or kind not in {"public_file", "private_summary"}:
            errors.append(f"{item_location}.kind: expected public_file or private_summary")
        _qualification_string(record.get("summary"), f"{item_location}.summary", errors, 1024)
        digest = _qualification_digest(record.get("sha256"), f"{item_location}.sha256", errors)
        if kind == "public_file":
            _validate_qualification_public_file(record.get("path"), digest, root,
                                                f"{item_location}.path", errors, file_budget)
        elif "path" in record:
            errors.append(f"{item_location}.path: private summaries must not expose a path")
        if isinstance(role, str) and role in role_fields:
            roles.setdefault(role, []).append(record)
        if role == "engine_build":
            revision = _qualification_digest(record.get("revision"), f"{item_location}.revision", errors,
                                             COMMIT_PATTERN)
            if revision is not None and engine_revision is not None and revision != engine_revision:
                errors.append(f"{item_location}.revision: does not match qualification.engineRevision")
        elif role == "consumer_build":
            revision = _qualification_digest(record.get("revision"), f"{item_location}.revision", errors,
                                             COMMIT_PATTERN)
            if revision is not None and consumer_revision is not None and revision != consumer_revision:
                errors.append(f"{item_location}.revision: does not match qualification.consumer.revision")
        elif role == "workload":
            revision = _qualification_digest(record.get("revision"), f"{item_location}.revision", errors,
                                             COMMIT_PATTERN)
            if revision is not None and consumer_revision is not None and revision != consumer_revision:
                errors.append(f"{item_location}.revision: does not match the independent consumer revision")
            if record.get("workloadId") != workload.get("id"):
                errors.append(f"{item_location}.workloadId: does not match qualification.workload.id")
            if record.get("workloadVersion") != workload.get("version"):
                errors.append(f"{item_location}.workloadVersion: does not match qualification.workload.version")
        elif role == "hardware_report":
            _qualification_identifier(record.get("tier"), f"{item_location}.tier", errors)
        elif role == "runtime_run":
            _qualification_identifier(record.get("tier"), f"{item_location}.tier", errors)
            _qualification_utc_timestamp(record.get("capturedAtUTC"),
                                         f"{item_location}.capturedAtUTC", errors)
            run_engine_revision = _qualification_digest(record.get("engineRevision"),
                                                        f"{item_location}.engineRevision", errors,
                                                        COMMIT_PATTERN)
            run_consumer_revision = _qualification_digest(record.get("consumerRevision"),
                                                          f"{item_location}.consumerRevision", errors,
                                                          COMMIT_PATTERN)
            if run_engine_revision is not None and run_engine_revision != engine_revision:
                errors.append(f"{item_location}.engineRevision: does not match qualification.engineRevision")
            if run_consumer_revision is not None and run_consumer_revision != consumer_revision:
                errors.append(f"{item_location}.consumerRevision: does not match qualification.consumer.revision")
            if record.get("workloadId") != workload.get("id"):
                errors.append(f"{item_location}.workloadId: does not match qualification.workload.id")
            if record.get("workloadVersion") != workload.get("version"):
                errors.append(f"{item_location}.workloadVersion: does not match qualification.workload.version")
            _qualification_string(record.get("outputMode"), f"{item_location}.outputMode", errors, 64)
            _qualification_digest(record.get("resultSha256"),
                                  f"{item_location}.resultSha256", errors)
        elif role == "offline_run":
            run_engine_revision = _qualification_digest(record.get("engineRevision"),
                                                        f"{item_location}.engineRevision", errors,
                                                        COMMIT_PATTERN)
            run_consumer_revision = _qualification_digest(record.get("consumerRevision"),
                                                          f"{item_location}.consumerRevision", errors,
                                                          COMMIT_PATTERN)
            if run_engine_revision is not None and run_engine_revision != engine_revision:
                errors.append(f"{item_location}.engineRevision: does not match qualification.engineRevision")
            if run_consumer_revision is not None and run_consumer_revision != consumer_revision:
                errors.append(f"{item_location}.consumerRevision: does not match qualification.consumer.revision")
            if record.get("workloadId") != workload.get("id"):
                errors.append(f"{item_location}.workloadId: does not match qualification.workload.id")
            if record.get("workloadVersion") != workload.get("version"):
                errors.append(f"{item_location}.workloadVersion: does not match qualification.workload.version")
            _qualification_utc_timestamp(record.get("startedAtUTC"),
                                         f"{item_location}.startedAtUTC", errors)
            _qualification_utc_timestamp(record.get("completedAtUTC"),
                                         f"{item_location}.completedAtUTC", errors)

    for required_role in ("engine_build", "consumer_build", "workload"):
        if len(roles.get(required_role, [])) != 1:
            errors.append(f"{location}: expected exactly one {required_role} evidence record")
    hardware_records = roles.get("hardware_report", [])
    if runtime_evidence:
        runtime_records = roles.get("runtime_run", [])
        if len(hardware_records) != len(runtime_evidence):
            errors.append(f"{location}: expected one hardware_report evidence record per claimed runtime tier")
        if len(runtime_records) != len(runtime_evidence):
            errors.append(f"{location}: expected one runtime_run evidence record per claimed runtime tier")
        for tier, expected in runtime_evidence.items():
            matching = [item for item in hardware_records if item.get("tier") == tier]
            if len(matching) != 1:
                errors.append(f"{location}: expected one hardware report for tier {tier}")
            elif matching[0].get("sha256") != expected.get("hardwareSha256"):
                errors.append(f"{location}: hardware report digest does not match tier {tier}")
            matching_runs = [item for item in runtime_records if item.get("tier") == tier]
            if len(matching_runs) != 1:
                errors.append(f"{location}: expected one runtime run evidence record for tier {tier}")
            else:
                run = matching_runs[0]
                if run.get("sha256") != expected.get("runSha256"):
                    errors.append(f"{location}: runtime run digest does not match tier {tier}")
                for field in ("capturedAtUTC", "outputMode", "engineRevision", "consumerRevision",
                              "workloadId", "workloadVersion", "resultSha256"):
                    if run.get(field) != expected.get(field):
                        errors.append(f"{location}: runtime run {field} does not match tier {tier}")
        if roles.get("offline_run"):
            errors.append(f"{location}: runtime qualification may not include offline_run evidence")
    else:
        if hardware_records:
            errors.append(f"{location}: offline-tool qualification may not include hardware_report evidence")
        if roles.get("runtime_run"):
            errors.append(f"{location}: offline-tool qualification may not include runtime_run evidence")
        offline_records = roles.get("offline_run", [])
        if len(offline_records) != 1:
            errors.append(f"{location}: expected exactly one offline_run evidence record")
        elif offline_run is not None:
            offline_evidence = offline_records[0]
            if offline_evidence.get("sha256") != offline_run.get("runEvidenceSha256"):
                errors.append(f"{location}: offline_run evidence digest does not match the underlying run artifact")
            if offline_evidence.get("resultSha256") != offline_run.get("resultSha256"):
                errors.append(f"{location}: offline_run result digest does not match the embedded offlineRun record")
            for field in ("engineRevision", "consumerRevision", "workloadId", "workloadVersion",
                          "startedAtUTC", "completedAtUTC"):
                expected_value = (engine_revision if field == "engineRevision" else
                                  consumer_revision if field == "consumerRevision" else
                                  workload.get("id") if field == "workloadId" else
                                  workload.get("version") if field == "workloadVersion" else
                                  offline_run.get(field))
                if offline_evidence.get(field) != expected_value:
                    errors.append(f"{location}: offline_run {field} does not match the qualification record")


def _validate_failure_recovery(value: Any, location: str, errors: list[str]) -> None:
    checks = _qualification_array(value, location, errors, 1, MAX_QUALIFICATION_CHECKS)
    if checks is None:
        return
    seen: set[str] = set()
    for index, item in enumerate(checks):
        item_location = f"{location}[{index}]"
        check = _qualification_object(item, item_location, errors)
        if check is None:
            continue
        fields = {"id", "failure", "recovery", "result"}
        _qualification_fields(check, fields, fields, item_location, errors)
        identifier = _qualification_identifier(check.get("id"), f"{item_location}.id", errors)
        if identifier is not None and identifier in seen:
            errors.append(f"{item_location}.id: duplicate failure/recovery check {identifier}")
        elif identifier is not None:
            seen.add(identifier)
        _qualification_string(check.get("failure"), f"{item_location}.failure", errors, 512)
        _qualification_string(check.get("recovery"), f"{item_location}.recovery", errors, 512)
        if check.get("result") != "passed":
            errors.append(f"{item_location}.result: failure/recovery checks must pass")


def _validate_exclusions(value: Any, location: str, errors: list[str]) -> None:
    exclusions = _qualification_array(value, location, errors, 0, MAX_QUALIFICATION_EXCLUSIONS)
    if exclusions is None:
        return
    seen: set[str] = set()
    for index, item in enumerate(exclusions):
        item_location = f"{location}[{index}]"
        exclusion = _qualification_object(item, item_location, errors)
        if exclusion is None:
            continue
        fields = {"id", "reason"}
        _qualification_fields(exclusion, fields, fields, item_location, errors)
        identifier = _qualification_identifier(exclusion.get("id"), f"{item_location}.id", errors)
        if identifier is not None and identifier in seen:
            errors.append(f"{item_location}.id: duplicate exclusion {identifier}")
        elif identifier is not None:
            seen.add(identifier)
        _qualification_string(exclusion.get("reason"), f"{item_location}.reason", errors, 512)


def _validate_qualification(qualification: Any, capability_id: str, root: Path, location: str,
                            errors: list[str], file_budget: dict[str, int]) -> None:
    record = _qualification_object(qualification, location, errors)
    if record is None:
        return
    common_fields = {"schemaVersion", "capabilityId", "supportedScope", "engineRevision", "consumer",
                     "workload", "acceptanceBudgets", "evidence", "failureRecoveryChecks", "review",
                     "exclusions"}
    workload = _qualification_object(record.get("workload"), f"{location}.workload", errors)
    kind = workload.get("kind") if workload is not None else None
    if kind == "runtime":
        fields = common_fields | {"requiredTiers", "tierResults"}
    elif kind == "offline_tool":
        fields = common_fields | {"offlineRun"}
    else:
        fields = common_fields
        errors.append(f"{location}.workload.kind: expected runtime or offline_tool")
    _qualification_fields(record, fields, fields, location, errors)
    if type(record.get("schemaVersion")) is not int or record.get("schemaVersion") != 1:
        errors.append(f"{location}.schemaVersion: expected qualification schema version 1")
    if record.get("capabilityId") != capability_id:
        errors.append(f"{location}.capabilityId: does not match capability {capability_id}")
    _qualification_string(record.get("supportedScope"), f"{location}.supportedScope", errors, 512)
    engine_revision = _qualification_digest(record.get("engineRevision"), f"{location}.engineRevision",
                                           errors, COMMIT_PATTERN)

    consumer = _qualification_object(record.get("consumer"), f"{location}.consumer", errors)
    consumer_revision: str | None = None
    if consumer is not None:
        consumer_fields = {"id", "revision"}
        _qualification_fields(consumer, consumer_fields, consumer_fields, f"{location}.consumer", errors)
        _qualification_identifier(consumer.get("id"), f"{location}.consumer.id", errors)
        consumer_revision = _qualification_digest(consumer.get("revision"),
                                                  f"{location}.consumer.revision", errors, COMMIT_PATTERN)

    workload_id: str | None = None
    workload_version: str | None = None
    if workload is not None:
        workload_fields = {"id", "version", "revision", "kind"}
        _qualification_fields(workload, workload_fields, workload_fields, f"{location}.workload", errors)
        workload_id = _qualification_identifier(workload.get("id"), f"{location}.workload.id", errors)
        workload_version = _qualification_string(workload.get("version"), f"{location}.workload.version", errors, 64)
        workload_revision = _qualification_digest(workload.get("revision"), f"{location}.workload.revision",
                                                  errors, COMMIT_PATTERN)
        if (workload_revision is not None and consumer_revision is not None
                and workload_revision != consumer_revision):
            errors.append(f"{location}.workload.revision: must match the independent consumer revision")

    budget_gates = _validate_budget(record.get("acceptanceBudgets"), f"{location}.acceptanceBudgets", errors)
    runtime_evidence: dict[str, dict[str, Any]] = {}
    offline_run: dict[str, Any] | None = None
    run_timestamps: list[tuple[datetime, str]] = []
    if kind == "runtime":
        required_tiers = _qualification_array(record.get("requiredTiers"), f"{location}.requiredTiers", errors,
                                              1, MAX_QUALIFICATION_TIERS)
        tier_ids: list[str] = []
        if required_tiers is not None:
            for index, value in enumerate(required_tiers):
                tier_id = _qualification_identifier(value, f"{location}.requiredTiers[{index}]", errors)
                if tier_id is not None:
                    if tier_id in tier_ids:
                        errors.append(f"{location}.requiredTiers[{index}]: duplicate required tier {tier_id}")
                    else:
                        tier_ids.append(tier_id)
        results = _qualification_array(record.get("tierResults"), f"{location}.tierResults", errors,
                                       1, MAX_QUALIFICATION_TIERS)
        result_ids: set[str] = set()
        if results is not None:
            for index, item in enumerate(results):
                result_location = f"{location}.tierResults[{index}]"
                result = _qualification_object(item, result_location, errors)
                if result is None:
                    continue
                result_fields = {"tier", "testedHardware", "outputMode", "capturedAtUTC",
                                 "runEvidenceSha256", "resultSha256", "result", "hardwareReport",
                                 "gateResults", "measurements"}
                _qualification_fields(result, result_fields, result_fields, result_location, errors)
                tier = _qualification_identifier(result.get("tier"), f"{result_location}.tier", errors)
                if tier is not None:
                    if tier in result_ids:
                        errors.append(f"{result_location}.tier: duplicate tier result {tier}")
                    result_ids.add(tier)
                _qualification_string(result.get("testedHardware"), f"{result_location}.testedHardware", errors, 128)
                _qualification_string(result.get("outputMode"), f"{result_location}.outputMode", errors, 64)
                captured_at = _qualification_utc_timestamp(result.get("capturedAtUTC"),
                                                           f"{result_location}.capturedAtUTC", errors)
                if captured_at is not None:
                    run_timestamps.append((captured_at, f"{result_location}.capturedAtUTC"))
                run_digest = _qualification_digest(result.get("runEvidenceSha256"),
                                                   f"{result_location}.runEvidenceSha256", errors)
                result_digest = _qualification_digest(result.get("resultSha256"),
                                                      f"{result_location}.resultSha256", errors)
                snapshot = {key: value for key, value in result.items() if key != "resultSha256"}
                if result_digest is not None:
                    try:
                        if _canonical_sha256(snapshot) != result_digest:
                            errors.append(f"{result_location}.resultSha256: does not match this tier's recorded result")
                    except (TypeError, ValueError, UnicodeError):
                        errors.append(f"{result_location}.resultSha256: tier result cannot be canonically encoded")
                if result.get("result") != "passed":
                    errors.append(f"{result_location}.result: every claimed runtime tier must pass")
                hardware = _qualification_object(result.get("hardwareReport"),
                                                 f"{result_location}.hardwareReport", errors)
                if hardware is not None:
                    hardware_fields = {"sha256", "report"}
                    _qualification_fields(hardware, hardware_fields, hardware_fields,
                                          f"{result_location}.hardwareReport", errors)
                    report_digest = _qualification_digest(hardware.get("sha256"),
                                                          f"{result_location}.hardwareReport.sha256", errors)
                    report = hardware.get("report")
                    report_location = f"{result_location}.hardwareReport.report"
                    _validate_native_hardware_report(report, report_location, errors)
                    if report_digest is not None:
                        try:
                            if _canonical_sha256(report) != report_digest:
                                errors.append(f"{result_location}.hardwareReport.sha256: does not match the canonical NativeHardwareReport")
                        except (TypeError, ValueError, UnicodeError):
                            errors.append(f"{result_location}.hardwareReport.sha256: NativeHardwareReport cannot be canonically encoded")
                    if tier is not None and report_digest is not None:
                        runtime_evidence[tier] = {
                            "hardwareSha256": report_digest,
                            "runSha256": run_digest,
                            "capturedAtUTC": result.get("capturedAtUTC"),
                            "outputMode": result.get("outputMode"),
                            "engineRevision": engine_revision,
                            "consumerRevision": consumer_revision,
                            "workloadId": workload_id,
                            "workloadVersion": workload_version,
                            "resultSha256": result_digest,
                        }
                elif tier is not None:
                    runtime_evidence[tier] = {
                        "hardwareSha256": None,
                        "runSha256": run_digest,
                        "capturedAtUTC": result.get("capturedAtUTC"),
                        "outputMode": result.get("outputMode"),
                        "engineRevision": engine_revision,
                        "consumerRevision": consumer_revision,
                        "workloadId": workload_id,
                        "workloadVersion": workload_version,
                        "resultSha256": result_digest,
                    }
                measurements = _validate_measurements(result.get("measurements"),
                                                      f"{result_location}.measurements", errors)
                _validate_gate_results(result.get("gateResults"), budget_gates, measurements,
                                       f"{result_location}.gateResults", errors)
        if set(tier_ids) != result_ids:
            missing = set(tier_ids) - result_ids
            unexpected = result_ids - set(tier_ids)
            if missing:
                errors.append(f"{location}.tierResults: missing required tier results {', '.join(sorted(missing))}")
            if unexpected:
                errors.append(f"{location}.tierResults: contains undeclared tiers {', '.join(sorted(unexpected))}")
    elif kind == "offline_tool":
        offline_location = f"{location}.offlineRun"
        offline = _qualification_object(record.get("offlineRun"), offline_location, errors)
        if offline is not None:
            offline_run = offline
            offline_fields = {"physicalHost", "startedAtUTC", "completedAtUTC", "elapsedSeconds",
                              "peakMemoryBytes", "memoryInapplicableReason", "result",
                              "runEvidenceSha256", "resultSha256",
                              "gateResults", "measurements"}
            _qualification_fields(offline, offline_fields, offline_fields, offline_location, errors)
            host = _qualification_object(offline.get("physicalHost"), f"{offline_location}.physicalHost", errors)
            if host is not None:
                host_fields = {"modelIdentifier", "macOSVersion", "architecture", "activeLogicalCPUCount",
                               "physicalMemoryBytes"}
                _qualification_fields(host, host_fields, host_fields, f"{offline_location}.physicalHost", errors)
                _qualification_string(host.get("modelIdentifier"),
                                      f"{offline_location}.physicalHost.modelIdentifier", errors, 128)
                _qualification_string(host.get("macOSVersion"),
                                      f"{offline_location}.physicalHost.macOSVersion", errors, 64)
                _qualification_string(host.get("architecture"),
                                      f"{offline_location}.physicalHost.architecture", errors, 32)
                _qualification_integer(host.get("activeLogicalCPUCount"),
                                       f"{offline_location}.physicalHost.activeLogicalCPUCount", errors,
                                       maximum=1_048_576)
                _qualification_integer(host.get("physicalMemoryBytes"),
                                       f"{offline_location}.physicalHost.physicalMemoryBytes", errors)
            started_at = _qualification_utc_timestamp(offline.get("startedAtUTC"),
                                                      f"{offline_location}.startedAtUTC", errors)
            completed_at = _qualification_utc_timestamp(offline.get("completedAtUTC"),
                                                        f"{offline_location}.completedAtUTC", errors)
            if started_at is not None:
                run_timestamps.append((started_at, f"{offline_location}.startedAtUTC"))
            if completed_at is not None:
                run_timestamps.append((completed_at, f"{offline_location}.completedAtUTC"))
            if started_at is not None and completed_at is not None and completed_at < started_at:
                errors.append(f"{offline_location}.completedAtUTC: must be at or after startedAtUTC")
            _qualification_number(offline.get("elapsedSeconds"), f"{offline_location}.elapsedSeconds",
                                 errors, minimum=0.000001, maximum=31_536_000)
            peak_memory = offline.get("peakMemoryBytes")
            memory_reason = offline.get("memoryInapplicableReason")
            if peak_memory is None:
                _qualification_string(memory_reason, f"{offline_location}.memoryInapplicableReason", errors, 512)
            else:
                _qualification_integer(peak_memory, f"{offline_location}.peakMemoryBytes", errors)
                if memory_reason is not None:
                    errors.append(f"{offline_location}.memoryInapplicableReason: must be null when memory is measured")
            if offline.get("result") != "passed":
                errors.append(f"{offline_location}.result: offline qualification must pass")
            _qualification_digest(offline.get("runEvidenceSha256"),
                                  f"{offline_location}.runEvidenceSha256", errors)
            offline_result_digest = _qualification_digest(offline.get("resultSha256"),
                                                          f"{offline_location}.resultSha256", errors)
            if offline_result_digest is not None:
                snapshot = {key: item for key, item in offline.items() if key != "resultSha256"}
                try:
                    if _canonical_sha256(snapshot) != offline_result_digest:
                        errors.append(f"{offline_location}.resultSha256: does not match the canonical offline run record")
                except (TypeError, ValueError, UnicodeError):
                    errors.append(f"{offline_location}.resultSha256: offline run cannot be canonically encoded")
            measurements = _validate_measurements(offline.get("measurements"),
                                                  f"{offline_location}.measurements", errors)
            _validate_gate_results(offline.get("gateResults"), budget_gates, measurements,
                                   f"{offline_location}.gateResults", errors)

    _validate_qualification_evidence(record.get("evidence"), root, f"{location}.evidence", errors,
                                     file_budget, engine_revision, consumer_revision,
                                     workload if workload is not None else {}, runtime_evidence, offline_run)

    checks = _qualification_array(record.get("failureRecoveryChecks"),
                                  f"{location}.failureRecoveryChecks", errors, 1,
                                  MAX_QUALIFICATION_CHECKS)
    if checks is not None:
        _validate_failure_recovery(checks, f"{location}.failureRecoveryChecks", errors)
    review = _qualification_object(record.get("review"), f"{location}.review", errors)
    if review is not None:
        review_fields = {"decision", "reviewer", "reviewedAtUTC"}
        _qualification_fields(review, review_fields, review_fields, f"{location}.review", errors)
        if review.get("decision") != "approved":
            errors.append(f"{location}.review.decision: Level 3 requires an approved reviewer decision")
        _qualification_string(review.get("reviewer"), f"{location}.review.reviewer", errors, 128)
        reviewed_at = _qualification_utc_timestamp(review.get("reviewedAtUTC"),
                                                   f"{location}.review.reviewedAtUTC", errors)
    else:
        reviewed_at = None
    budget_record = record.get("acceptanceBudgets")
    frozen_at = (_parse_qualification_utc_timestamp(budget_record.get("frozenAtUTC"))
                 if isinstance(budget_record, dict) else None)
    for run_at, timestamp_location in run_timestamps:
        if frozen_at is not None and run_at < frozen_at:
            errors.append(f"{timestamp_location}: capture must be at or after the frozen budget time")
        if reviewed_at is not None and run_at > reviewed_at:
            errors.append(f"{timestamp_location}: capture must be at or before the reviewer decision")
    if frozen_at is not None and reviewed_at is not None and frozen_at > reviewed_at:
        errors.append(f"{location}.acceptanceBudgets.frozenAtUTC: must be at or before the reviewer decision")
    _validate_exclusions(record.get("exclusions"), f"{location}.exclusions", errors)


def _validate_streetpack_limits(street: dict[str, Any], root: Path, errors: list[str]) -> None:
    source_path = root / "Sources/Assets/StreetPack.swift"
    try:
        source = source_path.read_text(encoding="utf-8")
    except OSError:
        errors.append("StreetPack implementation is unavailable for limit verification")
        return
    expressions = {
        "maximumBytes": r"maximumBytes\s*=\s*32\s*\*\s*1024",
        "maximumBuildings": r"maximumBuildings\s*=\s*64",
        "maximumInteriors": r"maximumInteriors\s*=\s*8",
        "maximumFootprintMeters": r"dimensions\.x\s*<=\s*256.*dimensions\.y\s*<=\s*256",
        "maximumAbsoluteCoordinateMeters": r"abs\(\$0\)\s*<=\s*1024",
    }
    limits = street.get("limits")
    if not isinstance(limits, dict):
        return
    for name, pattern in expressions.items():
        if not re.search(pattern, source, re.DOTALL) or limits.get(name) != {
            "maximumBytes": 32768,
            "maximumBuildings": 64,
            "maximumInteriors": 8,
            "maximumFootprintMeters": 256,
            "maximumAbsoluteCoordinateMeters": 1024,
        }[name]:
            errors.append(f"StreetPack registry limit {name} does not match its implementation")


def _validate_index(references: dict[str, list[str]], root: Path, errors: list[str],
                    expanded: dict[str, list[str]] | None = None) -> None:
    """Expand only the fixed repository index, never arbitrary evidence files."""
    if not references:
        return
    try:
        index = _decode_document(_read_member(root, Path(EVIDENCE_INDEX), MAX_REGISTRY_BYTES))
    except (OSError, ValueError, RuntimeError) as error:
        errors.append(f"evidence index: {error}")
        return
    if not isinstance(index, dict) or index.keys() != references.keys():
        errors.append("evidence index: expected exactly the referencing capability IDs")
        return
    for key, direct in references.items():
        paths = index[key]
        if not isinstance(paths, list) or not paths or EVIDENCE_INDEX in paths:
            errors.append(f"evidence index: invalid paths for {key}")
            continue
        _validate_evidence(direct + paths, root, f"index.{key}", errors)
    if expanded is not None and not errors:
        expanded.update(index)


RELEASE_CONTROLS = ("cleanInstall", "restartReplay", "failureRecovery", "hardwareFallback",
                    "visualReview", "apiCompatibility", "resourceDrain")
OFFLINE_CONTROLS = RELEASE_CONTROLS + (
    "distributionRights", "signing", "notarization", "cleanRepeat", "malformedInput",
    "interruptedOutput", "upgrade", "rollback")
RELEASE_MIN_SECONDS = (1800, 1800, 7200)
RUNTIME_BOUND_VERSION = 3


def runtime_candidate(qualification_sha, package_sha, name, tier):
    """Fields known before collection. Never include results or reviewer decisions."""
    return dict(schemaVersion=RUNTIME_BOUND_VERSION, qualificationSHA256=qualification_sha,
                packageSHA256=package_sha, tier=name, hardwareSHA256=tier.get("hardwareSHA256"),
                profileSHA256=tier.get("profileSHA256"), limits=tier.get("limits"))


def _runtime_approval(dossier, location, errors):
    fields = {"schemaVersion", "qualificationSHA256", "packageSHA256", "reviewer", "decision",
              "reviewedAtUTC", "tiers", "reviewSHA256", "approvalSHA256"}
    _qualification_fields(dossier, fields, fields, location, errors)
    review = _qualification_digest(dossier.get("reviewSHA256"), location + ".reviewSHA256", errors)
    approval = {k: v for k, v in dossier.items() if k != "approvalSHA256"}
    if dossier.get("approvalSHA256") != _canonical_sha256(approval):
        errors.append(location + ": stale approval for runtime evidence")
    return review


def _offline_profile(dossier, q, location, errors):
    profile = _qualification_object(dossier.get("offline"), location, errors)
    if profile is None:
        return None
    fields = {"hostSHA256", "toolVersion", "inputSHA256", "outputSHA256",
              "presentationInapplicableReason", "limits", "controls", "sessions"}
    _qualification_fields(profile, fields, fields, location, errors)
    if profile.get("hostSHA256") != _canonical_sha256(q["offlineRun"]["physicalHost"]):
        errors.append(location + ": expected the qualified offline host")
    for field in ("inputSHA256", "outputSHA256"):
        _qualification_digest(profile.get(field), location + "." + field, errors)
    _qualification_string(profile.get("toolVersion"), location + ".toolVersion", errors, 128)
    _qualification_string(profile.get("presentationInapplicableReason"), location + ".reason", errors)
    return profile


def _offline_session(session, limits, start, end, location, errors):
    fields = {"startUTC", "endUTC", "captureSHA256", "candidateSHA256", "result",
              "completedCooks", "p99CookMS", "peakResidentBytes", "growthBytes"}
    _qualification_fields(session, fields, fields, location, errors)
    count = _qualification_integer(session.get("completedCooks"), location + ".completedCooks", errors)
    minimum = _qualification_number(limits.get("minCooksPerHour"), location + ".minCooksPerHour",
                                    errors, 0.000001)
    if count and minimum and start and end and count * 3600 < minimum * (end - start).total_seconds():
        errors.append(location + ": insufficient sustained throughput")


def _validate_release(entry, root, location, errors, *, versions=None):
    """Keep the runtime and tool evidence contracts mutually exclusive."""
    before = len(errors)
    digest = _qualification_digest(entry.get("releaseSHA256"), location + ".releaseSHA256", errors)
    if not digest:
        return
    member = INDEX.parent / "release-evidence" / (digest + ".json")
    try:
        dossier = _decode_document(_read_member(root, member, MAX_REGISTRY_BYTES))
        actual = _canonical_sha256(dossier)
        expected = _canonical_sha256(entry["qualification"])
    except (OSError, ValueError, RecursionError):
        errors.append(location + ": missing, unsafe or invalid release dossier")
        return
    if not isinstance(dossier, dict) or actual != digest:
        errors.append(location + ": invalid release dossier digest or document")
        return
    q = entry["qualification"]
    offline = q["workload"]["kind"] == "offline_tool"
    if dossier.get("qualificationSHA256") != expected:
        errors.append(location + ": expected exact reviewed qualification")
        return
    version = dossier.get("schemaVersion")
    if type(version) is not int or version not in ((2,) if offline else (1, RUNTIME_BOUND_VERSION)):
        errors.append(location + ": unsupported release version for workload")
        return
    bound = version == RUNTIME_BOUND_VERSION
    package = _qualification_digest(dossier.get("packageSHA256"), location + ".package", errors)
    _qualification_string(dossier.get("reviewer"), location + ".reviewer", errors, 128)
    if dossier.get("decision") != "approved":
        errors.append(location + ": release approval required")
    approved = _qualification_utc_timestamp(dossier.get("reviewedAtUTC"), location + ".review", errors)
    qualified = _parse_qualification_utc_timestamp(q["review"]["reviewedAtUTC"])
    if approved and approved < qualified:
        errors.append(location + ": release review predates qualification")
    seen = set()
    if offline:
        fields = {"schemaVersion", "qualificationSHA256", "packageSHA256", "reviewer",
                  "decision", "reviewedAtUTC", "offline", "reviewSHA256", "approvalSHA256"}
        _qualification_fields(dossier, fields, fields, location, errors)
        _qualification_digest(dossier.get("reviewSHA256"), location + ".reviewSHA256", errors)
        profile = _offline_profile(dossier, q, location + ".offline", errors)
        if len(errors) != before:
            return
        # Every receipt must refer to the same frozen candidate. Changing the
        # package, host or budget must invalidate old controls and captures.
        candidate = _canonical_sha256(dict(
            qualificationSHA256=expected, packageSHA256=dossier["packageSHA256"],
            offline={k: v for k, v in profile.items() if k not in ("controls", "sessions")}))
        approval = dict(candidateSHA256=candidate, controls=profile["controls"], sessions=profile["sessions"],
                        **{k: dossier[k] for k in ("reviewSHA256", "reviewer", "reviewedAtUTC", "decision")})
        if dossier["approvalSHA256"] != _canonical_sha256(approval):
            errors.append(location + ": stale approval for offline evidence")
        seen.update(item["sha256"] for item in q["evidence"])
        seen.update([profile["inputSHA256"], profile["outputSHA256"], dossier["packageSHA256"]])
        if dossier["reviewSHA256"] in seen:
            errors.append(location + ": release review must have its own artifact")
        seen.add(dossier["reviewSHA256"])
        profiles = [("offline", profile)]
    else:
        tiers = dossier.get("tiers")
        if "offline" in dossier or not isinstance(tiers, dict) or set(tiers) != set(q["requiredTiers"]):
            errors.append(location + ": release tiers must match qualification")
            return
        profiles = list(tiers.items())
        hardware = {r["tier"]: r["hardwareReport"]["sha256"] for r in q["tierResults"]}
        # A sustained capture must be a separate artifact from qualification,
        # the package and every control, including controls in later tiers.
        seen.update(item["sha256"] for item in q["evidence"])
        seen.add(package)
        if bound:
            seen.update(p["profileSHA256"] for _, p in profiles
                        if isinstance(p, dict) and isinstance(p.get("profileSHA256"), str))
        for name, profile in profiles:
            controls = profile.get("controls") if isinstance(profile, dict) else None
            if isinstance(controls, dict):
                for control in controls.values():
                    if isinstance(control, dict) and isinstance(control.get("sha256"), str):
                        if bound and control["sha256"] in seen:
                            errors.append(location + "." + name + ": reused runtime control evidence")
                        seen.add(control["sha256"])
        if bound:
            review = _runtime_approval(dossier, location, errors)
            if review in seen:
                errors.append(location + ": release review must have its own artifact")
            seen.add(review)
        elif "approvalSHA256" in dossier or "reviewSHA256" in dossier:
            errors.append(location + ": bound approval requires runtime v3")
    for name, raw in profiles:
        label = location + "." + name
        tier = _qualification_object(raw, label, errors)
        if tier is None:
            continue
        if not offline and tier.get("hardwareSHA256") != hardware[name]:
            errors.append(label + ": hardware mismatch")
        if bound:
            fields = {"hardwareSHA256", "profileSHA256", "limits", "controls", "sessions"}
            _qualification_fields(tier, fields, fields, label, errors)
            _qualification_digest(tier.get("profileSHA256"), label + ".profileSHA256", errors)
            candidate = _canonical_sha256(runtime_candidate(expected, package, name, tier))
        elif not offline and "profileSHA256" in tier:
            errors.append(label + ": bound profile requires runtime v3")
        controls = tier.get("controls")
        if not isinstance(controls, dict) or set(controls) != set(OFFLINE_CONTROLS if offline else RELEASE_CONTROLS):
            errors.append(label + ": incomplete control evidence")
        else:
            for key, value in controls.items():
                if not isinstance(value, dict) or value.get("result") != "passed":
                    errors.append(label + "." + key + ": control did not pass")
                    continue
                artifact = _qualification_digest(value.get("sha256"), label + "." + key, errors)
                if bound:
                    fields = {"result", "sha256", "candidateSHA256"}
                    _qualification_fields(value, fields, fields, label + "." + key, errors)
                if offline or bound:
                    if value.get("candidateSHA256") != candidate:
                        errors.append(label + "." + key + ": different candidate")
                elif "candidateSHA256" in value:
                    errors.append(label + "." + key + ": bound control requires runtime v3")
                if offline:
                    if artifact == dossier["reviewSHA256"]:
                        errors.append(label + "." + key + ": review reused as control")
                    seen.add(artifact)
        limits = _qualification_object(tier.get("limits"), label + ".limits", errors)
        sessions = _qualification_array(tier.get("sessions"), label + ".sessions", errors, 3, 3)
        if not limits or not sessions:
            errors.append(label + ": require two sustained runs and a soak")
            continue
        previous = _qualification_utc_timestamp(limits.get("frozenAtUTC"), label + ".freeze", errors)
        if offline or bound:
            fields = {"frozenAtUTC", "peakResidentBytes", "growthBytes"}
            fields.update({"minCooksPerHour", "p99CookMS"} if offline else {"p99FrameMS"})
            _qualification_fields(limits, fields, fields, label + ".limits", errors)
        for index, (session, duration) in enumerate(zip(sessions, RELEASE_MIN_SECONDS)):
            key = f"{label}.sessions[{index}]"
            if not _qualification_object(session, key, errors):
                errors.append(key + ": missing session")
                continue
            start = _qualification_utc_timestamp(session.get("startUTC"), key + ".start", errors)
            end = _qualification_utc_timestamp(session.get("endUTC"), key + ".end", errors)
            if start and end and previous and approved and (
                    start < previous or end > approved or (end - start).total_seconds() < duration):
                errors.append(key + ": invalid ordering or insufficient duration")
            previous = end
            if offline or bound:
                if start and start < qualified:
                    errors.append(key + ": session predates qualification")
                if session.get("candidateSHA256") != candidate:
                    errors.append(key + ": different candidate")
            if offline:
                _offline_session(session, limits, start, end, key, errors)
            elif bound:
                fields = {"startUTC", "endUTC", "captureSHA256", "frameTimesSHA256", "candidateSHA256",
                          "result", "p99FrameMS", "peakResidentBytes", "growthBytes"}
                _qualification_fields(session, fields, fields, key, errors)
                times = _qualification_digest(session.get("frameTimesSHA256"), key + ".frameTimesSHA256", errors)
                if times in seen:
                    errors.append(key + ": duplicate frame times")
                seen.add(times)
            elif "candidateSHA256" in session or "frameTimesSHA256" in session:
                errors.append(key + ": bound session requires runtime v3")
            evidence = _qualification_digest(session.get("captureSHA256"), key + ".capture", errors)
            if evidence in seen:
                errors.append(key + ": duplicate capture")
            seen.add(evidence)
            if session.get("result") != "passed":
                errors.append(key + ": session did not pass")
            latency = "p99CookMS" if offline else "p99FrameMS"
            for metric in (latency, "peakResidentBytes", "growthBytes"):
                integer = (offline or bound) and metric.endswith("Bytes")
                parse = _qualification_integer if integer else _qualification_number
                minimum = 0 if metric == "growthBytes" else (1 if integer else 0.000001)
                limit = parse(limits.get(metric), label + "." + metric, errors, minimum)
                value = parse(session.get(metric), key + "." + metric, errors, minimum)
                if limit is not None and value is not None and value > limit:
                    errors.append(key + ": exceeded " + metric)
    if len(errors) == before:
        if versions is not None:
            versions[entry["id"]] = version
        return dossier["packageSHA256"]


def validate_document(document: Any, root: Path = ROOT, *,
                      expanded_evidence: dict[str, list[str]] | None = None,
                      release_versions: dict[str, int] | None = None,
                      release_packages: dict[str, str] | None = None) -> list[str]:
    errors: list[str] = []
    if not isinstance(document, dict):
        return ["root: expected a JSON object"]
    if type(document.get("schemaVersion")) is not int or document["schemaVersion"] != 2:
        errors.append("schemaVersion: expected integer 2")
    if not _is_nonempty_string(document.get("project"), 128):
        errors.append("project: expected a non-empty string")
    scale = document.get("maturityScale")
    expected_scale = [{"level": level, "name": name} for level, name in MATURITY_LEVELS.items()]
    if scale != expected_scale:
        errors.append("maturityScale: must define the required Levels 0–4 in order")

    world = document.get("worldExtent")
    if not isinstance(world, dict):
        errors.append("worldExtent: expected an object")
    else:
        if world.get("policy") != "game_defined":
            errors.append("worldExtent.policy: must be game_defined")
        if "engineWideMaximumExtentMeters" not in world or world.get("engineWideMaximumExtentMeters") is not None:
            errors.append("worldExtent.engineWideMaximumExtentMeters: must be null (no global map extent cap)")
        if not _is_nonempty_string(world.get("meaning"), 1024):
            errors.append("worldExtent.meaning: expected a plain-language explanation")
        if not _is_nonempty_string(world.get("boundedOperations"), 1024):
            errors.append("worldExtent.boundedOperations: local resource limits must be described")
        lab_formats = world.get("labFormats")
        if not isinstance(lab_formats, list) or len(lab_formats) > 16:
            errors.append("worldExtent.labFormats: expected a bounded array")
        else:
            street = next((item for item in lab_formats if isinstance(item, dict) and item.get("id") == "StreetPack"), None)
            expected = {
                "maximumBytes": 32768,
                "maximumBuildings": 64,
                "maximumInteriors": 8,
                "maximumFootprintMeters": 256,
                "maximumAbsoluteCoordinateMeters": 1024,
            }
            if street is None or street.get("scope") != "laboratory_only" or street.get("limits") != expected:
                errors.append("worldExtent.labFormats: StreetPack lab-only limits are missing or inaccurate")
            if street is not None:
                _validate_streetpack_limits(street, root, errors)
                _validate_evidence(street.get("evidence"), root, "StreetPack evidence", errors)

    capabilities = document.get("capabilities")
    if not isinstance(capabilities, list) or not 1 <= len(capabilities) <= MAX_CAPABILITIES:
        errors.append(f"capabilities: expected 1..{MAX_CAPABILITIES} entries")
        return errors

    seen: set[str] = set()
    indexed: dict[str, list[str]] = {}
    qualification_file_budget = {"count": 0, "bytes": 0}
    capability_by_id: dict[str, dict[str, Any]] = {}
    for index, entry in enumerate(capabilities):
        label = f"capabilities[{index}]"
        if not isinstance(entry, dict):
            errors.append(f"{label}: expected an object")
            continue
        identifier = entry.get("id")
        if not isinstance(identifier, str) or not ID_PATTERN.fullmatch(identifier):
            errors.append(f"{label}.id: expected a lower-case stable identifier")
        elif identifier in seen:
            errors.append(f"{label}.id: duplicate identifier {identifier}")
        else:
            seen.add(identifier)
        if not _is_nonempty_string(entry.get("area"), 64):
            errors.append(f"{label}.area: expected a non-empty string")
        level = entry.get("maturityLevel")
        maturity = entry.get("maturity")
        if type(level) is not int or level not in MATURITY_LEVELS:
            errors.append(f"{label}.maturityLevel: expected integer 0..4")
        elif maturity != MATURITY_LEVELS[level]:
            errors.append(f"{label}.maturity: does not match maturity level {level}")
        elif isinstance(identifier, str):
            capability_by_id[identifier] = entry
        if not _is_nonempty_string(entry.get("summary")):
            errors.append(f"{label}.summary: expected a non-empty string")
        if not _is_nonempty_string(entry.get("limitations")):
            errors.append(f"{label}.limitations: expected explicit boundaries")
        _validate_evidence(entry.get("evidence"), root, f"{label}.evidence", errors)
        paths = entry.get("evidence")
        if isinstance(identifier, str) and isinstance(paths, list) and EVIDENCE_INDEX in paths:
            indexed[identifier] = [item for item in paths if item != EVIDENCE_INDEX]
        if type(level) is int and level in (3, 4):
            before = len(errors)
            qualification_id = identifier if isinstance(identifier, str) else label
            _validate_qualification(entry.get("qualification"), qualification_id, root,
                                    f"capabilities.{qualification_id}.qualification", errors,
                                    qualification_file_budget)
            if level == 4 and len(errors) == before:
                package = _validate_release(entry, root, label, errors, versions=release_versions)
                if release_packages is not None and package is not None:
                    release_packages[qualification_id] = package

    graph: dict[str, list[str]] = {}
    for identifier, entry in capability_by_id.items():
        dependencies = entry.get("dependencies")
        if not isinstance(dependencies, list) or len(dependencies) > MAX_CAPABILITIES:
            errors.append(f"capabilities.{identifier}.dependencies: expected a bounded array")
            graph[identifier] = []
            continue
        if len(dependencies) != len(set(item for item in dependencies if isinstance(item, str))):
            errors.append(f"capabilities.{identifier}.dependencies: duplicate dependency")
        valid: list[str] = []
        for dependency in dependencies:
            if not isinstance(dependency, str) or dependency not in capability_by_id:
                errors.append(f"capabilities.{identifier}.dependencies: unknown capability {dependency}")
            elif dependency == identifier:
                errors.append(f"capabilities.{identifier}.dependencies: self-dependency")
            else:
                valid.append(dependency)
        graph[identifier] = valid

    visiting: set[str] = set()
    visited: set[str] = set()

    def visit(identifier: str) -> None:
        if identifier in visited:
            return
        if identifier in visiting:
            errors.append(f"capabilities: dependency cycle includes {identifier}")
            return
        visiting.add(identifier)
        for dependency in graph.get(identifier, []):
            visit(dependency)
        visiting.remove(identifier)
        visited.add(identifier)

    for identifier in graph:
        visit(identifier)

    _validate_index(indexed, root, errors, expanded_evidence)
    roadmap = document.get("implementationRoadmap")
    if not isinstance(roadmap, list) or not 1 <= len(roadmap) <= MAX_ROADMAP_ITEMS:
        errors.append(f"implementationRoadmap: expected 1..{MAX_ROADMAP_ITEMS} entries")
    else:
        roadmap_ids: set[str] = set()
        required_roadmap_fields = {
            "priority": ("P0", "P1", "P2"),
            "nextGate": (),
            "technicalDebt": (),
            "securityRisks": (),
            "performanceBottlenecks": (),
            "hardwareValidationGaps": (),
        }
        for index, item in enumerate(roadmap):
            label = f"implementationRoadmap[{index}]"
            if not isinstance(item, dict):
                errors.append(f"{label}: expected an object")
                continue
            identifier = item.get("id")
            if not isinstance(identifier, str) or not ID_PATTERN.fullmatch(identifier):
                errors.append(f"{label}.id: expected a lower-case stable identifier")
            elif identifier in roadmap_ids:
                errors.append(f"{label}.id: duplicate roadmap identifier {identifier}")
            else:
                roadmap_ids.add(identifier)
            for field, allowed in required_roadmap_fields.items():
                value = item.get(field)
                if allowed and value not in allowed:
                    errors.append(f"{label}.{field}: expected one of {allowed}")
                elif not allowed and not _is_nonempty_string(value, 2048):
                    errors.append(f"{label}.{field}: expected a non-empty summary")
            dependencies = item.get("dependencies")
            if not isinstance(dependencies, list) or len(dependencies) > MAX_CAPABILITIES:
                errors.append(f"{label}.dependencies: expected a bounded array")
            else:
                for dependency in dependencies:
                    if not isinstance(dependency, str) or dependency not in capability_by_id:
                        errors.append(f"{label}.dependencies: unknown capability {dependency}")
            _validate_evidence(item.get("evidence"), root, f"{label}.evidence", errors)
    return errors


def _decode_document(raw: bytes) -> Any:
    text = raw.decode("utf-8-sig")
    if _exceeds_json_nesting_depth(text):
        raise ValueError(f"registry nesting exceeds {MAX_JSON_NESTING_DEPTH} levels")
    return json.loads(text, object_pairs_hook=_pairs_without_duplicate_keys,
                      parse_constant=_reject_json_constant)


def _read_member(root: Path, member: Path, limit: int) -> bytes:
    """Walk fixed relative components without following links or blocking on a FIFO."""
    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
    parent = os.open(root, flags | os.O_DIRECTORY)
    try:
        for part in member.parts[:-1]:
            child = os.open(part, flags | os.O_DIRECTORY, dir_fd=parent)
            os.close(parent)
            parent = child
        fd = os.open(member.name, flags, dir_fd=parent)
        try:
            info = os.fstat(fd)
            if not stat.S_ISREG(info.st_mode) or not 0 < info.st_size <= limit:
                raise ValueError(f"{member.name}: expected regular file of 1..{limit} bytes")
            with os.fdopen(fd, "rb", closefd=False) as stream:
                data = stream.read(limit + 1)
            if len(data) != info.st_size:
                raise ValueError(f"{member.name}: size changed during read")
            return data
        finally:
            os.close(fd)
    finally:
        os.close(parent)


def load_index(root: Path = ROOT) -> tuple[dict, list]:
    """Resolve only the repository index. Evidence files never trigger further reads."""
    document = _decode_document(_read_member(root, INDEX, MAX_REGISTRY_BYTES))
    if (not isinstance(document, dict) or type(document.get("schemaVersion")) is not int
            or document["schemaVersion"] != 3):
        raise ValueError("expected capability index version 3")
    entries = document.get("capabilities")
    if not isinstance(entries, list) or not 1 <= len(entries) <= MAX_CAPABILITIES:
        raise ValueError("invalid index capability count")
    remaining = MAX_RECORD_TOTAL_BYTES
    for i, entry in enumerate(entries):
        if not isinstance(entry, dict) or "qualification" in entry:
            raise ValueError(f"capabilities[{i}]: expected index entry without inline qualification")
        if entry.get("maturityLevel") not in (3, 4):
            if "qualificationSHA256" in entry:
                raise ValueError(f"capabilities[{i}]: unexpected qualification reference")
            continue
        digest = entry.pop("qualificationSHA256", None)
        if not isinstance(digest, str) or not SHA256_PATTERN.fullmatch(digest):
            raise ValueError(f"capabilities[{i}]: invalid qualification SHA-256")
        relative = INDEX.parent / "qualifications" / (digest + ".json")
        raw = _read_member(root, relative, min(remaining, MAX_RECORD_BYTES))
        remaining -= len(raw)
        if hashlib.sha256(raw).hexdigest() != digest:
            raise ValueError(f"capabilities[{i}]: qualification file digest mismatch")
        record = _decode_document(raw)
        if (not isinstance(record, dict) or record.get("capabilityId") != entry.get("id")
                or _canonical_sha256(record) != digest):
            raise ValueError(f"capabilities[{i}]: wrong qualification owner or noncanonical record")
        entry["qualification"] = record
    families = document.pop("families", None)
    if not isinstance(families, list) or not 1 <= len(families) <= MAX_ROADMAP_ITEMS:
        raise ValueError("expected bounded capability families")
    ids = {e["id"] for e in entries if isinstance(e.get("id"), str)}
    mapped, names = set(), set()
    for family in families:
        if not isinstance(family, dict) or set(family) != {"id", "issues", "relatedCapabilities", "nextGate"}:
            raise ValueError("invalid family fields")
        name, related, issues = family["id"], family["relatedCapabilities"], family["issues"]
        if (not _is_nonempty_string(name, 128) or not ID_PATTERN.fullmatch(name) or name in names
                or not _is_nonempty_string(family["nextGate"])
                or not isinstance(issues, list) or not 1 <= len(issues) <= 32
                or not all(type(n) is int and 0 < n <= 2**31 - 1 for n in issues)
                or len(set(issues)) != len(issues)
                or not isinstance(related, list) or len(related) > MAX_CAPABILITIES
                or not all(isinstance(k, str) and k in ids for k in related)
                or len(set(related)) != len(related)):
            raise ValueError("invalid family, issue or capability mapping")
        names.add(name)
        mapped.update(related)
    if mapped != ids:
        raise ValueError("missing capability family mapping")
    document["schemaVersion"] = 2
    return document, families


def load_registry(path: Path = REGISTRY) -> tuple[Any | None, str | None]:
    try:
        if path == REGISTRY:
            return load_index(ROOT)[0], None
        with path.open("rb") as source:
            raw = source.read(MAX_REGISTRY_BYTES + 1)
        if len(raw) > MAX_REGISTRY_BYTES:
            return None, f"registry exceeds {MAX_REGISTRY_BYTES} bytes"
        return _decode_document(raw), None
    except (OSError, ValueError, RecursionError) as error:
        return None, str(error)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--export-v2", action="store_true", help="emit the validated inline compatibility document")
    args = parser.parse_args()
    document, read_error = load_registry()
    if read_error is not None:
        print(f"capability registry: {read_error}", file=sys.stderr)
        return 1
    errors = validate_document(document)
    if errors:
        print("Capability registry is invalid:", file=sys.stderr)
        for error in errors:
            print(f"- {error}", file=sys.stderr)
        return 1
    if args.export_v2:
        encoded = json.dumps(document, ensure_ascii=False, allow_nan=False, separators=(",", ":")).encode()
        if len(encoded) + 1 > MAX_REGISTRY_BYTES:
            print("registry exceeds the v2 compatibility limit, use the compact index", file=sys.stderr)
            return 1
        sys.stdout.buffer.write(encoded + b"\n")
    else:
        print(f"Capability registry valid ({len(document['capabilities'])} entries)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
