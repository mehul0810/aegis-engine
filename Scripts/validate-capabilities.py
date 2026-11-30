#!/usr/bin/env python3
"""Validate the machine-readable AEGIS capability registry (stdlib only)."""

from __future__ import annotations

import json
import re
import sys
from pathlib import Path, PurePosixPath
from typing import Any

ROOT = Path(__file__).resolve().parents[1]
REGISTRY = ROOT / "CAPABILITIES.json"
MAX_REGISTRY_BYTES = 256 * 1024
MAX_JSON_NESTING_DEPTH = 64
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


def _is_nonempty_string(value: Any, maximum: int = 2048) -> bool:
    return isinstance(value, str) and 0 < len(value.strip()) <= maximum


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


def validate_document(document: Any, root: Path = ROOT) -> list[str]:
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


def load_registry(path: Path = REGISTRY) -> tuple[Any | None, str | None]:
    try:
        with path.open("rb") as source:
            raw = source.read(MAX_REGISTRY_BYTES + 1)
        if len(raw) > MAX_REGISTRY_BYTES:
            return None, f"registry exceeds {MAX_REGISTRY_BYTES} bytes"
        text = raw.decode("utf-8-sig")
        if _exceeds_json_nesting_depth(text):
            return None, f"registry nesting exceeds {MAX_JSON_NESTING_DEPTH} levels"
        return json.loads(text), None
    except (OSError, ValueError, RecursionError) as error:
        return None, str(error)


def main() -> int:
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
    print(f"Capability registry valid ({len(document['capabilities'])} entries)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
