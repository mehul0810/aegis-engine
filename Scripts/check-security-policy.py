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
KNOWN_PERMISSION_SCOPES = {
    "actions", "attestations", "checks", "contents", "deployments", "discussions",
    "id-token", "issues", "models", "packages", "pages", "pull-requests",
    "repository-projects", "security-events", "statuses",
}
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


def require_dependency_inventory_entry(
    inventory: str, identity: str, location: str, revision: str, inventory_path: Path
) -> None:
    tick = chr(96)
    pattern = re.compile(
        rf"(?m)^\| {tick}{re.escape(identity)}{tick} \| {tick}{re.escape(location)}{tick} "
        rf"\| {tick}{re.escape(revision)}{tick} \| (?P<license>[^|]+) "
        rf"\| (?P<evidence>\[[^]\r\n]+\]\([^)\r\n]+\)) \|$"
    )
    match = pattern.search(inventory)
    if match is None:
        fail(f"dependency {identity}@{revision} needs a complete inventory row with license evidence in {inventory_path}")
    if not match.group("license").strip():
        fail(f"dependency {identity}@{revision} has no license recorded in {inventory_path}")
    evidence = re.fullmatch(r"\[(.+?)\]\((.+?)\)", match.group("evidence"))
    if evidence is None or not evidence.group(1).strip() or not evidence.group(2).strip():
        fail(f"dependency {identity}@{revision} has no usable license evidence link in {inventory_path}")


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
        if not isinstance(pin, dict) or not isinstance(pin.get("state"), dict):
            fail(f"malformed Package.resolved entry: {pin!r}")
        identity = pin.get("identity")
        location = pin.get("location")
        revision = pin["state"].get("revision")
        if not all(isinstance(value, str) and value for value in (identity, location, revision)):
            fail(f"malformed Package.resolved entry: {pin!r}")
        require_dependency_inventory_entry(inventory, identity, location, revision, INVENTORY)
        locked.add((identity, location, revision))
    print(f"Dependency inventory: {len(pins)} exact SwiftPM pin(s) with license evidence")
    return locked


def strip_yaml_comment(line: str) -> str:
    single_quoted = False
    double_quoted = False
    escaped = False
    index = 0
    while index < len(line):
        character = line[index]
        if double_quoted:
            if escaped:
                escaped = False
            elif character == chr(92):
                escaped = True
            elif character == chr(34):
                double_quoted = False
        elif single_quoted:
            if character == "'":
                if index + 1 < len(line) and line[index + 1] == "'":
                    index += 1
                else:
                    single_quoted = False
        elif character == chr(34):
            double_quoted = True
        elif character == "'":
            single_quoted = True
        elif character == "#" and (index == 0 or line[index - 1].isspace()):
            return line[:index].rstrip()
        index += 1
    return line.rstrip()

def workflow_yaml_lines(text: str) -> list[str]:
    """Return workflow syntax lines while ignoring comments and block-scalar bodies."""
    result = []
    block_parent_indent = None
    for raw in text.splitlines():
        indent = len(raw) - len(raw.lstrip(" "))
        if block_parent_indent is not None:
            if not raw.strip() or indent > block_parent_indent:
                continue
            block_parent_indent = None

        line = strip_yaml_comment(raw)
        result.append(line)
        if re.search(r":\s*[|>][0-9+-]*\s*$", line):
            sequence_mapping = re.match(r"^ *-\s+[^:]+:", line)
            block_parent_indent = indent + (2 if sequence_mapping else 0)
    return result



def yaml_mapping_key(line: str, key: str):
    escaped = re.escape(key)
    single_quoted = re.escape("'" + key + "'")
    double_quoted = re.escape(chr(34) + key + chr(34))
    return re.fullmatch(rf"([ ]*)(?:{escaped}|{single_quoted}|{double_quoted})[ \t]*:(.*)", line)



def reject_escaped_mapping_keys(lines: list[str], label: str) -> None:
    quoted_key = re.compile(r"""(?P<key>"[^"]*"|'[^']*')[ \t]*:""")
    for line_number, line in enumerate(lines, start=1):
        if re.search(r"(?<![A-Za-z0-9_])<<[ \t]*:", line):
            fail(f"{label} uses a YAML merge key at line {line_number}; this syntax is unsupported")
        for match in quoted_key.finditer(line):
            if chr(92) in match.group("key")[1:-1]:
                fail(f"{label} uses an escaped YAML mapping key at line {line_number}; this syntax is unsupported")


def validate_permissions_mapping(
    lines: list[str], index: int, parent_indent: int, label: str
) -> tuple[dict[str, str], int]:
    header = yaml_mapping_key(lines[index], "permissions")
    if header is None or len(header.group(1)) != parent_indent:
        fail(f"{label} has an unsupported permissions declaration at line {index + 1}")
    if header.group(2).strip():
        fail(f"{label} uses unsupported inline permissions syntax; use an explicit read/none mapping")

    values = {}
    child_indent = None
    cursor = index + 1
    while cursor < len(lines):
        candidate = lines[cursor]
        if not candidate.strip():
            cursor += 1
            continue
        indent = len(candidate) - len(candidate.lstrip(" "))
        if indent <= parent_indent:
            break
        entry = re.fullmatch(r"([ ]+)([a-z0-9-]+)[ \t]*:[ \t]*([a-z-]+)[ \t]*", candidate)
        if entry is None:
            fail(f"{label} has unsupported permissions syntax at line {cursor + 1}")
        if child_indent is None:
            child_indent = len(entry.group(1))
        if child_indent != len(entry.group(1)):
            fail(f"{label} has inconsistent permissions indentation at line {cursor + 1}")
        scope, value = entry.group(2), entry.group(3)
        if scope not in KNOWN_PERMISSION_SCOPES:
            fail(f"{label} uses an unknown GitHub permission scope: {scope}")
        if value not in ("read", "none"):
            fail(f"{label} grants {scope}: {value}; only explicit read or none permissions are allowed")
        if scope in values:
            fail(f"{label} repeats the {scope} permission")
        values[scope] = value
        cursor += 1

    if not values:
        fail(f"{label} has an empty permissions mapping")
    return values, cursor


def check_workflow_permissions(text: str, label: str) -> None:
    lines = workflow_yaml_lines(text)
    reject_escaped_mapping_keys(lines, label)
    top_level_contents_read = False
    for index, line in enumerate(lines):
        key = yaml_mapping_key(line, "permissions")
        if key is not None and len(key.group(1)) == 0:
            values, _ = validate_permissions_mapping(lines, index, 0, label)
            top_level_contents_read = values.get("contents") == "read"

    jobs_header = next(
        (
            (index, yaml_mapping_key(line, "jobs"))
            for index, line in enumerate(lines)
            if yaml_mapping_key(line, "jobs") is not None
            and len(yaml_mapping_key(line, "jobs").group(1)) == 0
        ),
        None,
    )
    if jobs_header is None or jobs_header[1].group(2).strip():
        fail(f"{label} must use an explicit top-level jobs mapping")

    jobs_index = jobs_header[0]
    first_job = None
    for index in range(jobs_index + 1, len(lines)):
        line = lines[index]
        if not line.strip():
            continue
        indent = len(line) - len(line.lstrip(" "))
        if indent == 0:
            break
        first_job = (index, indent)
        break
    if first_job is None:
        fail(f"{label} has no job entries")
    job_indent = first_job[1]
    current_job = []
    job_blocks = []
    for index in range(first_job[0], len(lines)):
        line = lines[index]
        if not line.strip():
            continue
        indent = len(line) - len(line.lstrip(" "))
        if indent == 0:
            if current_job:
                job_blocks.append(current_job)
            break
        if indent < job_indent:
            if current_job:
                job_blocks.append(current_job)
            break
        if indent == job_indent:
            if current_job:
                job_blocks.append(current_job)
            current_job = [index]
        elif current_job:
            current_job.append(index)
        else:
            fail(f"{label} has unsupported jobs indentation at line {index + 1}")
    else:
        if current_job:
            job_blocks.append(current_job)

    for block in job_blocks:
        job_line = lines[block[0]]
        job_key = re.fullmatch(r"[ ]*(?:[^:#'\"]+|'[^']+'|\"[^\"]+\")[ \t]*:(.*)", job_line)
        if job_key is None or job_key.group(1).strip():
            fail(f"{label} has unsupported job entry syntax at line {block[0] + 1}")
        property_indent = min(
            (
                len(lines[index]) - len(lines[index].lstrip(" "))
                for index in block[1:]
                if lines[index].strip()
            ),
            default=None,
        )
        if property_indent is None:
            continue
        permissions_lines = [
            index
            for index in block[1:]
            if yaml_mapping_key(lines[index], "permissions") is not None
            and len(yaml_mapping_key(lines[index], "permissions").group(1)) == property_indent
        ]
        if len(permissions_lines) > 1:
            fail(f"{label} repeats a job-level permissions declaration")
        for index in permissions_lines:
            validate_permissions_mapping(lines, index, property_indent, label)

    if not top_level_contents_read:
        fail(f"{label} must declare top-level contents: read")


def check_checkout_credentials(lines: list[str], use_index: int, label: str) -> None:
    use_line = lines[use_index]
    use_indent = len(use_line) - len(use_line.lstrip(" "))
    direct_item = re.match(r"^([ ]*)-[ ]+(.*)$", use_line)
    if direct_item is not None and yaml_mapping_key(
        direct_item.group(1) + direct_item.group(2), "uses"
    ) is not None:
        step_indent = len(direct_item.group(1))
        step_start = use_index
        property_indent = step_indent + 2
    else:
        step_start = None
        step_indent = None
        property_indent = use_indent
        for prior in range(use_index - 1, -1, -1):
            marker = re.match(r"^([ ]*)-[ ]+", lines[prior])
            if marker is not None and len(marker.group(1)) < use_indent:
                step_start = prior
                step_indent = len(marker.group(1))
                break
        if step_start is None:
            fail(f"{label} has an actions/checkout use outside a step")

    step_end = len(lines)
    for cursor in range(use_index + 1, len(lines)):
        candidate = lines[cursor]
        if not candidate.strip():
            continue
        candidate_indent = len(candidate) - len(candidate.lstrip(" "))
        if candidate_indent <= step_indent:
            step_end = cursor
            break

    with_blocks = 0
    safe_credentials = False
    for cursor in range(step_start + 1, step_end):
        with_key = yaml_mapping_key(lines[cursor], "with")
        if with_key is None or len(with_key.group(1)) != property_indent or with_key.group(2).strip():
            continue
        with_blocks += 1
        if with_blocks > 1:
            fail(f"{label} actions/checkout step has duplicate with mappings")
        option_indent = None
        credentials = []
        for option in range(cursor + 1, step_end):
            candidate = lines[option]
            if not candidate.strip():
                continue
            current_indent = len(candidate) - len(candidate.lstrip(" "))
            if current_indent <= property_indent:
                break
            if option_indent is None:
                option_indent = current_indent
            mapping = yaml_mapping_key(candidate, "persist-credentials")
            if current_indent == option_indent and mapping is not None:
                credentials.append(mapping.group(2).strip())
        if credentials != ["false"]:
            fail(f"{label} actions/checkout step must set with.persist-credentials: false exactly once")
        safe_credentials = True

    if with_blocks != 1 or not safe_credentials:
        fail(f"{label} actions/checkout step must set with.persist-credentials: false")




def check_workflow_actions(text: str, label: str, inventory: str) -> int:
    tick = chr(96)
    lines = workflow_yaml_lines(text)
    reject_escaped_mapping_keys(lines, label)
    action_count = 0
    for line_number, line in enumerate(lines, start=1):
        list_item = re.match(r"^([ ]*)-[ ]+(.*)$", line)
        if list_item is not None:
            candidate = list_item.group(1) + list_item.group(2)
        else:
            candidate = line
        key = yaml_mapping_key(candidate, "uses")
        if key is None:
            if re.search(r"(?:uses|'uses'|\"uses\")[ \t]*:", line):
                fail(f"{label} has unsupported uses syntax at line {line_number}")
            continue
        reference = key.group(2).strip()
        if len(reference) >= 2 and reference[0] == reference[-1] and reference[0] in ("'", chr(34)):
            reference = reference[1:-1]
        action, separator, revision = reference.rpartition("@")
        if not separator or re.fullmatch(r"[0-9a-fA-F]{40}", revision) is None:
            fail(f"{label} has a uses reference that is not pinned to a full commit SHA: {reference}")
        row = f"| {tick}{action}{tick} | {tick}{revision}{tick} |"
        if row not in inventory:
            fail(f"{action}@{revision} is missing from the action inventory")
        if action == "actions/checkout":
            check_checkout_credentials(lines, line_number - 1, label)
        action_count += 1
    return action_count


def check_workflow_policy() -> None:
    workflow_paths = sorted([*WORKFLOWS.glob("*.yml"), *WORKFLOWS.glob("*.yaml")])
    if not workflow_paths:
        fail("no GitHub Actions workflows found")
    inventory = INVENTORY.read_text(encoding="utf-8")
    action_count = 0
    for path in workflow_paths:
        text = path.read_text(encoding="utf-8")
        lines = workflow_yaml_lines(text)
        if any(yaml_mapping_key(line, "pull_request_target") is not None for line in lines):
            fail(f"{path.relative_to(ROOT)} uses pull_request_target")
        check_workflow_permissions(text, str(path.relative_to(ROOT)))
        action_count += check_workflow_actions(text, str(path.relative_to(ROOT)), inventory)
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
