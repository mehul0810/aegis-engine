#!/usr/bin/env python3
"""Check documented dependency/action policy and one-way engine module edges."""
from __future__ import annotations

import json
import re
import subprocess
from collections.abc import Callable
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
    "AegisMetal4Support": set(),
    "AegisPlatform": {"target:AegisCore", "target:AegisMetal", "target:AegisMetal4Support"},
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


_KEY = re.compile(r"([A-Za-z_][A-Za-z0-9_-]*):(?: (.*))?")
_CHECKOUT = re.compile(r"actions/checkout@([0-9a-f]{40})")
_BLOCK_STYLE = {"|", "|-", ">", ">-"}


class WorkflowPolicy:
    """Recognize the deliberately restricted block layout documented for AEGIS CI.

    This is not a YAML parser. Unsupported structures fail rather than disappearing from
    the check. Shell commands are separate, opaque data; a block body cannot define jobs
    or steps. Canonical indentation is part of the format, not inferred from the input.
    """

    def __init__(self, text: str, label: str, inventory: str) -> None:
        self.lines = text.split("\n")
        self.label = label
        self.inventory = inventory
        self.index = 0
        self.actions = 0

    def rejection(self, message: str) -> None:
        fail(f"{self.label}:{self.index + 1}: {message}")

    def peek(self) -> str | None:
        while self.index < len(self.lines):
            line = self.lines[self.index]
            if line.strip(" ") and not line.lstrip(" ").startswith("#"):
                return line
            self.index += 1
        return None

    def entry(self, line: str) -> tuple[str, str]:
        match = _KEY.fullmatch(line)
        if match is None:
            self.rejection("expected a plain block mapping key with canonical spacing")
        return match.group(1), (match.group(2) or "").rstrip(" ")

    def consume(self, key: str, seen: set[str]) -> None:
        if key in seen:
            self.rejection(f"duplicate {key} key")
        seen.add(key)
        self.index += 1

    def mapping(self, indent: int, handler: Callable[[str, str], None]) -> set[str]:
        seen: set[str] = set()
        while (line := self.peek()) is not None:
            spaces = len(line) - len(line.lstrip(" "))
            if spaces < indent:
                break
            if spaces != indent:
                self.rejection(f"expected a mapping at indent {indent}")
            key, value = self.entry(line[indent:])
            self.consume(key, seen)
            handler(key, value)
        if not seen:
            self.rejection("expected a nonempty mapping")
        return seen

    def block_header(self, key: str, value: str) -> None:
        if value:
            self.rejection(f"{key} must use a plain block form")

    def scalar(self, key: str, value: str) -> None:
        if (not value or value[0] in " \"'[]{}&*!|>?%@`#-:"
                or ": " in value or value.endswith(":") or " #" in value or "\t" in value):
            self.rejection(f"{key} must use a simple, single-line plain scalar")

    def events(self, key: str, value: str) -> None:
        if key not in {"push", "pull_request"}:
            self.rejection(f"unsupported workflow event {key}")
        self.block_header(key, value)

    def permissions(self, indent: int) -> dict[str, str]:
        values = {}

        def permission(key: str, value: str) -> None:
            if key not in KNOWN_PERMISSION_SCOPES or value not in {"read", "none"}:
                self.rejection("permissions must be explicit read/none scopes")
            values[key] = value

        self.mapping(indent, permission)
        return values

    def shell(self, value: str) -> None:
        if value not in _BLOCK_STYLE:
            self.scalar("run", value)
            return
        start = self.index
        saw_content = False
        while self.index < len(self.lines):
            line = self.lines[self.index]
            if line.strip(" "):
                indent = len(line) - len(line.lstrip(" "))
                if indent < 10:
                    break
                if not saw_content and indent != 10:
                    self.rejection("run block content must begin at indent 10")
                saw_content = True
            self.index += 1
        if not saw_content:
            fail(f"{self.label}:{start}: run block must contain a command")

    def step(self, first: str) -> None:
        seen: set[str] = set()

        def prop(key: str, value: str) -> None:
            if key == "run":
                self.shell(value)
            elif key == "name":
                self.scalar(key, value)
            elif key == "uses":
                action, comment, tail = value.partition(" #")
                if comment and not tail.strip():
                    self.rejection("empty action pin comment")
                pin = _CHECKOUT.fullmatch(action.rstrip(" "))
                if pin is None:
                    self.rejection("only a full-SHA actions/checkout step is supported")
                if f"| `actions/checkout` | `{pin.group(1)}` |" not in self.inventory:
                    self.rejection("the checkout SHA must be recorded in the action inventory")
                self.actions += 1
            elif key == "with":
                self.block_header(key, value)

                def option(option_key: str, option_value: str) -> None:
                    if option_key != "persist-credentials" or option_value != "false":
                        self.rejection("checkout must set exactly with.persist-credentials: false")

                self.mapping(10, option)
            else:
                self.rejection(f"unsupported step property {key}")

        key, value = self.entry(first)
        self.consume(key, seen)
        prop(key, value)
        while (line := self.peek()) is not None:
            indent = len(line) - len(line.lstrip(" "))
            if indent <= 6:
                break
            if indent != 8:
                self.rejection("step properties must use indent 8")
            key, value = self.entry(line[8:])
            self.consume(key, seen)
            prop(key, value)
        if ("run" in seen) == ("uses" in seen) or ("with" in seen) != ("uses" in seen):
            self.rejection("expected one run step or one checkout step with explicit credentials policy")

    def steps(self) -> None:
        count = 0
        while (line := self.peek()) is not None:
            indent = len(line) - len(line.lstrip(" "))
            if indent < 6:
                break
            if not line.startswith("      - "):
                self.rejection("expected a step at indent 6")
            self.step(line[8:])
            count += 1
        if not count:
            self.rejection("a job must have at least one step")

    def job(self, key: str, value: str) -> None:
        self.block_header(key, value)

        def prop(prop_key: str, prop_value: str) -> None:
            if prop_key == "name":
                self.scalar(prop_key, prop_value)
            elif prop_key == "runs-on":
                if re.fullmatch(r"macos-[0-9]+", prop_value) is None:
                    self.rejection("runs-on must identify a versioned hosted macOS runner")
            elif prop_key == "timeout-minutes":
                if re.fullmatch(r"[1-9][0-9]{0,2}", prop_value) is None:
                    self.rejection("timeout-minutes must be a positive decimal")
            elif prop_key == "permissions":
                self.block_header(prop_key, prop_value)
                self.permissions(6)
            elif prop_key == "steps":
                self.block_header(prop_key, prop_value)
                self.steps()
            else:
                self.rejection(f"unsupported job property {prop_key}")

        if not {"runs-on", "steps"} <= self.mapping(4, prop):
            self.rejection(f"job {key} must specify runs-on and steps")

    def parse(self) -> int:
        def top(key: str, value: str) -> None:
            if key == "name":
                self.scalar(key, value)
            elif key == "on":
                self.block_header(key, value)
                self.mapping(2, self.events)
            elif key == "permissions":
                self.block_header(key, value)
                if self.permissions(2).get("contents") != "read":
                    self.rejection("top-level permissions must declare contents: read")
            elif key == "jobs":
                self.block_header(key, value)
                self.mapping(2, self.job)
            else:
                self.rejection(f"unsupported workflow property {key}")

        if not {"on", "permissions", "jobs"} <= self.mapping(0, top):
            self.rejection("workflow must specify on, permissions, and jobs")
        return self.actions


def validate_workflow(text: str, label: str, inventory: str) -> int:
    # GitHub workflow files use LF and ASCII structural punctuation. Refuse unexpected
    # control characters globally so the recognizer and provider agree on line boundaries.
    if any((ord(char) < 32 and char != "\n") or ord(char) in (127, 133, 8232, 8233)
           for char in text):
        fail(f"{label}: use LF and spaces, without control characters")
    return WorkflowPolicy(text, label, inventory).parse()


def check_workflow_policy() -> None:
    workflow_paths = sorted([*WORKFLOWS.glob("*.yml"), *WORKFLOWS.glob("*.yaml")])
    if not workflow_paths:
        fail("no GitHub Actions workflows found")
    inventory = INVENTORY.read_text(encoding="utf-8")
    action_count = sum(
        validate_workflow(path.read_bytes().decode("utf-8"), str(path.relative_to(ROOT)), inventory)
        for path in workflow_paths
    )
    if action_count == 0:
        fail("no GitHub Actions checkout steps were found to inventory")
    print(f"Workflow policy: {len(workflow_paths)} canonical workflow(s), "
          f"{action_count} pinned checkout step(s), explicit read-only permissions")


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
