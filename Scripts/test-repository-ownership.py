#!/usr/bin/env python3
"""Generate or check the repository ownership map from SwiftPM and local metadata."""

from __future__ import annotations

import argparse
from collections import defaultdict
import html
import json
import os
import re
import subprocess
import sys
from pathlib import Path
from pathlib import PurePosixPath
from urllib.parse import unquote, urlsplit


ROOT = Path(__file__).resolve().parents[1]
METADATA_PATH = ROOT / "Documentation/development/repository-map.json"
OUTPUT_PATH = ROOT / "Documentation/development/repository-ownership.md"
DOCS_TO_CHECK = (
    ROOT / "README.md",
    ROOT / "ARCHITECTURE.md",
    ROOT / "Documentation/development/repository-and-stack.md",
    OUTPUT_PATH,
)
STATUS_NAMES = {"Implemented", "Implemented elsewhere", "Reserved", "Planned"}
MARKDOWN_LINK = re.compile(r"(!?)\[[^\]]+\]\((?:<([^>]+)>|([^\s)]+))(?:\s+[^)]*)?\)")
FENCED_BLOCK = re.compile(r"(?ms)^\s*```[^\n]*\n.*?^\s*```\s*$")
HEADING = re.compile(r"^\s{0,3}#{1,6}\s+(.+?)\s*#*\s*$")


class OwnershipError(Exception):
    pass


def markdown_slug(value: str) -> str:
    value = html.unescape(value)
    value = re.sub(r"<[^>]*>", "", value)
    value = re.sub(r"\[([^\]]+)\]\([^)]*\)", r"\1", value)
    value = re.sub(r"[`*_~]", "", value).lower().strip()
    value = re.sub(r"[^\w\s-]", "", value, flags=re.UNICODE)
    value = re.sub(r"[\s-]+", "-", value)
    return value.strip("-")


def markdown_anchors(path: Path) -> set[str]:
    text = path.read_text(encoding="utf-8")
    text = FENCED_BLOCK.sub("", text)
    anchors: set[str] = set()
    counts: dict[str, int] = defaultdict(int)
    for line in text.splitlines():
        match = HEADING.match(line)
        if match is None:
            continue
        base = markdown_slug(match.group(1))
        count = counts[base]
        counts[base] += 1
        anchors.add(base if count == 0 else f"{base}-{count}")
    for match in re.finditer(r"<a\s+(?:id|name)=['\"]([^'\"]+)['\"]", text, re.IGNORECASE):
        anchors.add(match.group(1))
    return anchors


def verify_markdown_links(path: Path) -> list[str]:
    errors: list[str] = []
    text = FENCED_BLOCK.sub("", path.read_text(encoding="utf-8"))
    for match in MARKDOWN_LINK.finditer(text):
        target = match.group(2) or match.group(3) or ""
        parsed = urlsplit(html.unescape(target))
        if parsed.scheme or parsed.netloc:
            continue
        relative_path = unquote(parsed.path)
        destination = (path.parent / relative_path).resolve() if relative_path else path.resolve()
        try:
            destination.relative_to(ROOT.resolve())
        except ValueError:
            errors.append(f"{path.relative_to(ROOT)}: link escapes the repository: {target}")
            continue
        if not destination.exists():
            errors.append(f"{path.relative_to(ROOT)}: missing local link target: {target}")
            continue
        if parsed.fragment and destination.is_file() and destination.suffix.lower() == ".md":
            anchors = markdown_anchors(destination)
            fragment = unquote(parsed.fragment)
            if fragment not in anchors:
                errors.append(f"{path.relative_to(ROOT)}: missing heading anchor in link: {target}")
    return errors


def dump_swift_package() -> dict:
    result = subprocess.run(
        ["swift", "package", "dump-package"],
        cwd=ROOT,
        check=False,
        capture_output=True,
        text=True,
    )
    if result.returncode != 0:
        detail = result.stderr.strip() or result.stdout.strip() or f"exit {result.returncode}"
        raise OwnershipError(f"swift package dump-package failed: {detail}")
    try:
        return json.loads(result.stdout)
    except json.JSONDecodeError as error:
        raise OwnershipError(f"swift package dump-package returned invalid JSON: {error}") from error


def product_kind(product: dict) -> str:
    product_type = product.get("type", {})
    if "library" in product_type:
        return "library"
    if "executable" in product_type:
        return "executable"
    return ", ".join(sorted(product_type)) or "product"


def target_source_location(target: dict) -> str:
    path = target.get("path", ".")
    sources = target.get("sources") or []
    if sources:
        source_root = ", ".join(
            f"`{path}/{item}`" if path not in ("", ".") else f"`{item}`"
            for item in sources
        )
    else:
        source_root = f"`{path}`"
    resources = [
        f"`{path}/{resource['path']}`" if path not in ("", ".") else f"`{resource['path']}`"
        for resource in target.get("resources", [])
    ]
    if resources:
        source_root += "; resources: " + ", ".join(resources)
    return source_root


def tracked_empty_directories() -> list[str]:
    result = subprocess.run(
        ["git", "ls-files", "-z"],
        cwd=ROOT,
        check=False,
        capture_output=True,
    )
    if result.returncode != 0:
        detail = result.stderr.decode("utf-8", errors="replace").strip() or f"exit {result.returncode}"
        raise OwnershipError(f"git ls-files failed: {detail}")
    tracked_paths = {item for item in result.stdout.decode("utf-8").split("\0") if item}
    directories = set()
    for item in tracked_paths:
        tracked_path = PurePosixPath(item)
        if tracked_path.name != ".gitkeep":
            continue
        directory = tracked_path.parent.as_posix()
        prefix = directory + "/"
        if not any(other != item and other.startswith(prefix) for other in tracked_paths):
            directories.add(directory)
    return sorted(directories)


def validate_metadata(package: dict, metadata: dict) -> None:
    if metadata.get("schemaVersion") != 1:
        raise OwnershipError("repository-map.json must use schemaVersion 1")
    target_summaries = metadata.get("targetSummaries", {})
    targets = package.get("targets", [])
    names = [target.get("name") for target in targets]
    if any(not isinstance(name, str) or not name for name in names) or len(names) != len(set(names)):
        raise OwnershipError("SwiftPM returned an invalid or duplicate target name")
    current = set(names)
    described = set(target_summaries)
    missing = sorted(current - described)
    stale = sorted(described - current)
    if missing or stale:
        details = []
        if missing:
            details.append("add summaries for new target(s): " + ", ".join(missing))
        if stale:
            details.append("remove stale target summary(ies): " + ", ".join(stale))
        raise OwnershipError("SwiftPM target inventory changed; " + "; ".join(details))

    for workflow in metadata.get("workflows", []):
        if workflow.get("status") not in STATUS_NAMES:
            raise OwnershipError(f"unsupported workflow status for {workflow.get('topic')!r}")
        for field in ("entry", "tests", "docs"):
            value = workflow.get(field)
            if value and not (ROOT / value).exists():
                raise OwnershipError(f"{workflow.get('topic')}: missing {field} path {value!r}")
            if value and field != "entry" and not (ROOT / value).is_file():
                raise OwnershipError(f"{workflow.get('topic')}: {field} must be a file: {value!r}")

    placeholders = set(tracked_empty_directories())
    overrides = metadata.get("emptyDirectoryOverrides", {})
    stale_overrides = sorted(set(overrides) - placeholders)
    if stale_overrides:
        raise OwnershipError("empty-directory metadata no longer matches: " + ", ".join(stale_overrides))
    for directory, override in overrides.items():
        if override.get("status") not in STATUS_NAMES:
            raise OwnershipError(f"unsupported status for empty directory {directory!r}")
        entry = override.get("entry")
        if entry and not link_target_exists(entry):
            raise OwnershipError(f"{directory}: missing entry or roadmap link {entry!r}")
        roadmap = override.get("roadmap")
        if roadmap and not link_target_exists(roadmap):
            raise OwnershipError(f"{directory}: missing roadmap link {roadmap!r}")

    products = package.get("products", [])
    unknown_product_targets = sorted(
        {target for product in products for target in product.get("targets", [])} - current
    )
    if unknown_product_targets:
        raise OwnershipError("SwiftPM product references unknown targets: " + ", ".join(unknown_product_targets))


def link_target_exists(reference: str) -> bool:
    parsed = urlsplit(reference)
    if parsed.scheme or parsed.netloc:
        return True
    path = (ROOT / unquote(parsed.path)).resolve()
    try:
        path.relative_to(ROOT.resolve())
    except ValueError:
        return False
    if not path.exists():
        return False
    if parsed.fragment and path.is_file() and path.suffix.lower() == ".md":
        return unquote(parsed.fragment) in markdown_anchors(path)
    return True


def local_link(reference: str, label: str, document: Path) -> str:
    parsed = urlsplit(reference)
    target = Path(unquote(parsed.path))
    relative = Path(os.path.relpath(ROOT / target, document.parent)) if parsed.path else Path()
    url = relative.as_posix()
    if parsed.fragment:
        url += "#" + parsed.fragment
    return f"[{label}]({url})"


def build_markdown(package: dict, metadata: dict) -> str:
    targets = package.get("targets", [])
    products_by_target: dict[str, list[str]] = defaultdict(list)
    for product in package.get("products", []):
        label = f"`{product['name']}` ({product_kind(product)})"
        for target_name in product.get("targets", []):
            products_by_target[target_name].append(label)

    lines = [
        "# Repository ownership map",
        "",
        "Generated by `python3 Scripts/test-repository-ownership.py --write`. The target inventory and product links come from `swift package dump-package`; update `Documentation/development/repository-map.json` when an owner, supported workflow, or placeholder status changes.",
        "",
        "**Status meanings:** Implemented means there is a current code or tool entry point; Implemented elsewhere means the named folder is empty but its responsibility lives at another path; Planned links to an existing roadmap gate; Reserved means there is no implementation or dedicated roadmap gate for that placeholder. These labels do not establish production qualification or a stable SDK. See [capability evidence and limits](../../CAPABILITIES.json) for maturity details.",
        "",
        "## Consumer entry points",
        "",
        "| Area | Status | Start here | Scope and current limit |",
        "| --- | --- | --- | --- |",
    ]
    for workflow in metadata.get("workflows", []):
        entry = local_link(workflow["entry"], f"`{workflow['entry']}`", OUTPUT_PATH)
        if workflow.get("command"):
            entry += f"<br>`{workflow['command']}`"
        if workflow.get("tests"):
            entry += "<br>Regression: " + local_link(workflow["tests"], f"`{workflow['tests']}`", OUTPUT_PATH)
        if workflow.get("docs"):
            entry += "<br>Guide: " + local_link(workflow["docs"], "documentation", OUTPUT_PATH)
        lines.append(f"| {workflow['topic']} | {workflow['status']} | {entry} | {workflow['scope']} |")

    lines.extend([
        "",
        "## SwiftPM targets and products",
        "",
        "`Package.swift` is the build and module source of truth. CMake is a thin wrapper: `cmake --build .build/cmake` delegates to `swift build -c release`, and its `aegis-test` target delegates to `swift test`. CMake does not declare a second set of engine targets.",
        "",
        "| Status | Target | SwiftPM type | Product | Source and resources | Ownership |",
        "| --- | --- | --- | --- | --- | --- |",
    ])
    for target in targets:
        name = target["name"]
        kind = target.get("type", "target")
        product = ", ".join(products_by_target.get(name, [])) or ("test target" if target.get("type") == "test" else "support target")
        source = target_source_location(target)
        summary = metadata["targetSummaries"][name]
        lines.append(f"| Implemented | `{name}` | {kind} | {product} | {source} | {summary} |")

    placeholders = tracked_empty_directories()
    overrides = metadata.get("emptyDirectoryOverrides", {})
    groups: dict[str, list[tuple[str, dict]]] = defaultdict(list)
    for directory in placeholders:
        record = overrides.get(directory, {
            "status": "Reserved",
            "entry": "ROADMAP.md#pending-production-work",
            "notes": "This empty tracked folder has no current implementation; consult the existing pending roadmap work before proposing an owner.",
        })
        groups[record["status"]].append((directory, record))

    lines.extend([
        "",
        "## Empty placeholder directories",
        "",
        "Only directories where `.gitkeep` is the only tracked file are listed. Nonempty source, shader, script, sample, and benchmark paths are represented by their owning targets or workflows above.",
        "",
        "| Status | Paths | Owner or existing roadmap item |",
        "| --- | --- | --- |",
    ])
    for status in ("Implemented elsewhere", "Planned", "Reserved"):
        records = groups.get(status, [])
        if not records:
            continue
        grouped_records: dict[tuple[str, str], list[str]] = defaultdict(list)
        for directory, record in records:
            grouped_records[(record.get("entry", ""), record.get("notes", ""))].append(directory)
        for (entry, note), directories in grouped_records.items():
            path_links = "<br>".join(
                local_link(directory, f"`{directory}/`", OUTPUT_PATH) for directory in directories
            )
            if not entry and status == "Reserved":
                entry = "ROADMAP.md#pending-production-work"
                note = "These empty tracked folders have no dedicated owner or roadmap gate; review pending production work before proposing one."
            if entry.startswith("ROADMAP.md#"):
                label = "ROADMAP.md: " + entry.split("#", 1)[1].replace("-", " ")
            else:
                label = f"`{entry}`"
            owner = local_link(entry, label, OUTPUT_PATH) if entry else ""
            if record.get("roadmap"):
                owner += "<br>Roadmap: " + local_link(record["roadmap"], "remaining evidence", OUTPUT_PATH)
            lines.append(f"| {status} | {path_links} | {owner}: {note} |")

    lines.extend([
        "",
        "## Update and verify",
        "",
        "Edit the metadata, then regenerate this page with `python3 Scripts/test-repository-ownership.py --write`. Run `python3 Scripts/test-repository-ownership.py` to compare the checked-in page with the current SwiftPM manifest, catch stale target names and placeholder classifications, and verify local file and heading links in this page, [the README](../../README.md), [the architecture overview](../../ARCHITECTURE.md), and [the repository stack guide](repository-and-stack.md). Run `python3 Scripts/test-repository-ownership-regressions.py` for CLI regressions covering stale targets, broken links, and untracked local files. CI runs both checks.",
        "",
    ])
    return "\n".join(lines)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--write", action="store_true", help="rewrite the checked-in ownership page")
    mode.add_argument("--check", action="store_true", help="check generated content and local links (default)")
    args = parser.parse_args()

    try:
        metadata = json.loads(METADATA_PATH.read_text(encoding="utf-8"))
        package = dump_swift_package()
        validate_metadata(package, metadata)
        expected = build_markdown(package, metadata)
        if args.write:
            OUTPUT_PATH.write_text(expected, encoding="utf-8")
            print(f"Wrote {OUTPUT_PATH.relative_to(ROOT)} from {len(package.get('targets', []))} SwiftPM targets.")
        else:
            if not OUTPUT_PATH.is_file():
                raise OwnershipError(f"missing generated page {OUTPUT_PATH.relative_to(ROOT)}; run with --write")
            actual = OUTPUT_PATH.read_text(encoding="utf-8")
            if actual != expected:
                raise OwnershipError(f"{OUTPUT_PATH.relative_to(ROOT)} is stale; run with --write and review the result")
            print(f"Checked {len(package.get('targets', []))} SwiftPM targets and generated ownership page.")

        link_errors = [error for document in DOCS_TO_CHECK for error in verify_markdown_links(document)]
        if link_errors:
            raise OwnershipError("local documentation link check failed:\n- " + "\n- ".join(link_errors))
        print(f"Checked local file and heading links in {len(DOCS_TO_CHECK)} documentation files.")
    except (OSError, json.JSONDecodeError, OwnershipError) as error:
        print(f"repository ownership check failed: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
