#!/usr/bin/env python3
"""Check documented dependency/action policy and one-way engine module edges."""
from __future__ import annotations

import json
import re
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
INVENTORY = ROOT / "Documentation/security/quality-gates.md"
WORKFLOWS = ROOT / ".github/workflows"
EXPECTED_ENGINE_EDGES = {
    "AegisCore": set(),
    "AegisAssets": {"target:AegisCore"},
    "AegisPhysicsBridge": {"product:JoltPhysics"},
    "AegisPhysics": {"target:AegisPhysicsBridge"},
    "AegisMetal": {"target:AegisCore"},
    "AegisPlatform": {"target:AegisCore", "target:AegisMetal"},
}
EXPECTED_LIBRARY_PRODUCTS = {
    "AegisCore": {"AegisCore"},
    "AegisAssets": {"AegisAssets"},
    "AegisPhysics": {"AegisPhysics"},
    "AegisMetal": {"AegisMetal"},
    "AegisPlatform": {"AegisPlatform"},
}


def fail(message: str) -> None:
    raise SystemExit(f"Security policy check failed: {message}")


def check_dependency_inventory() -> set[tuple[str, str, str]]:
    try:
        resolved = json.loads((ROOT / "Package.resolved").read_text(encoding="utf-8"))
        inventory = INVENTORY.read_text(encoding="utf-8")
    except (OSError, json.JSONDecodeError) as error:
        fail(f"cannot read dependency lock or inventory: {error}")

    pins = resolved.get("pins")
    if not isinstance(pins, list):
        fail("Package.resolved has no pins array")
    locked = set()
    for pin in pins:
        identity = pin.get("identity")
        location = pin.get("location")
        revision = pin.get("state", {}).get("revision")
        if not all(isinstance(value, str) and value for value in (identity, location, revision)):
            fail(f"malformed Package.resolved entry: {pin!r}")
        row_prefix = f"| `{identity}` | `{location}` | `{revision}` |"
        if row_prefix not in inventory:
            fail(f"dependency {identity}@{revision} is missing from {INVENTORY.relative_to(ROOT)}")
        locked.add((identity, location, revision))
    print(f"Dependency inventory: {len(pins)} exact SwiftPM pin(s) documented")
    return locked


def check_workflow_policy() -> None:
    workflow_paths = sorted([*WORKFLOWS.glob("*.yml"), *WORKFLOWS.glob("*.yaml")])
    if not workflow_paths:
        fail("no GitHub Actions workflows found")
    inventory = INVENTORY.read_text(encoding="utf-8")
    action_count = 0
    for path in workflow_paths:
        text = path.read_text(encoding="utf-8")
        if re.search(r"(?m)^\s*pull_request_target\s*:", text):
            fail(f"{path.relative_to(ROOT)} uses pull_request_target")
        if not re.search(r"(?m)^permissions:[ \t]*\n  contents:[ \t]*read[ \t]*$", text):
            fail(f"{path.relative_to(ROOT)} must declare top-level contents: read")
        if re.search(r"(?im)^\s*permissions:\s*write-all\s*$", text):
            fail(f"{path.relative_to(ROOT)} grants write-all permissions")
        if re.search(r"(?im)^\s+(?:contents|actions|checks|issues|id-token|pull-requests|packages|security-events):\s*write\s*$", text):
            fail(f"{path.relative_to(ROOT)} grants a write permission")

        lines = text.splitlines()
        for index, line in enumerate(lines):
            match = re.match(r"\s*-\s*uses:\s*([^\s#]+)", line)
            if match is None:
                continue
            action_count += 1
            reference = match.group(1)
            action, separator, revision = reference.rpartition("@")
            if not separator or re.fullmatch(r"[0-9a-fA-F]{40}", revision) is None:
                fail(f"{path.relative_to(ROOT)} has an action that is not pinned to a full commit SHA: {reference}")
            if f"| `{action}` | `{revision}` |" not in inventory:
                fail(f"{action}@{revision} is missing from the action inventory")
            if action == "actions/checkout":
                indent = len(line) - len(line.lstrip())
                next_step = len(lines)
                for later in range(index + 1, len(lines)):
                    if re.match(rf"^\s{{{indent}}}-\s", lines[later]):
                        next_step = later
                        break
                if not re.search(r"(?m)^\s+persist-credentials:\s*false\s*$", "\n".join(lines[index:next_step])):
                    fail(f"{path.relative_to(ROOT)} checkout must set persist-credentials: false")
    if action_count == 0:
        fail("no GitHub Actions actions were found to inventory")
    print(f"Workflow policy: {len(workflow_paths)} workflow(s), {action_count} pinned action use(s), read-only permissions")


def check_module_boundaries(locked: set[tuple[str, str, str]]) -> None:
    result = subprocess.run(
        ["swift", "package", "dump-package"],
        cwd=ROOT,
        check=False,
        capture_output=True,
        text=True,
    )
    if result.returncode != 0:
        detail = (result.stderr or result.stdout).strip()
        fail("could not inspect SwiftPM target graph; module-boundary gate did not run. "
             f"Unsupported or failed runner/toolchain configuration: {detail}")
    try:
        manifest = json.loads(result.stdout)
    except json.JSONDecodeError as error:
        fail(f"swift package dump-package returned invalid JSON: {error}")

    targets = {target["name"]: target for target in manifest.get("targets", [])}
    regular_targets = {name for name, target in targets.items() if target.get("type") == "regular"}
    if regular_targets != set(EXPECTED_ENGINE_EDGES):
        fail(f"engine module targets changed: expected {sorted(EXPECTED_ENGINE_EDGES)}, got {sorted(regular_targets)}")
    missing = sorted(set(EXPECTED_ENGINE_EDGES) - set(targets))
    if missing:
        fail(f"expected engine targets are missing: {', '.join(missing)}")
    for name, expected in EXPECTED_ENGINE_EDGES.items():
        actual: set[str] = set()
        for dependency in targets[name].get("dependencies", []):
            if "target" in dependency:
                actual.add(f"target:{dependency['target'][0]}")
            elif "product" in dependency:
                actual.add(f"product:{dependency['product'][0]}")
            elif "byName" in dependency:
                actual.add(f"target:{dependency['byName'][0]}")
        if actual != expected:
            fail(f"{name} dependency edges changed: expected {sorted(expected)}, got {sorted(actual)}")

    products = {product["name"]: set(product.get("targets", []))
                for product in manifest.get("products", []) if product.get("type", {}).get("library") is not None}
    if products != EXPECTED_LIBRARY_PRODUCTS:
        fail(f"engine library products changed: expected {EXPECTED_LIBRARY_PRODUCTS}, got {products}")

    manifest_pins = set()
    for dependency in manifest.get("dependencies", []):
        source_control = dependency.get("sourceControl")
        if not isinstance(source_control, list) or len(source_control) != 1:
            fail(f"non-Git SwiftPM dependency requires an explicit inventory rule: {dependency!r}")
        source = source_control[0]
        remote = source.get("location", {}).get("remote", [])
        revision = source.get("requirement", {}).get("revision", [])
        if len(remote) != 1 or len(revision) != 1:
            fail(f"SwiftPM dependency must use one exact remote revision: {source!r}")
        manifest_pins.add((source.get("identity"), remote[0].get("urlString"), revision[0]))
    if manifest_pins != locked:
        fail(f"Package.swift and Package.resolved pins differ: manifest {sorted(manifest_pins)}, lock {sorted(locked)}")
    print("Module boundaries: engine library graph matches the documented one-way edges")


def main() -> None:
    locked = check_dependency_inventory()
    check_workflow_policy()
    check_module_boundaries(locked)
    print("Security policy check passed")


if __name__ == "__main__":
    main()
