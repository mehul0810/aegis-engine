#!/usr/bin/env python3
"""Check ADR filenames, first headings, and local Markdown link destinations."""

from __future__ import annotations

import os
import posixpath
import re
import subprocess
import sys
from pathlib import Path, PurePosixPath
from typing import Iterator
from urllib.parse import unquote

ROOT = Path(__file__).resolve().parents[1]
ADR_DIR = PurePosixPath("Documentation/adr")
FILENAME = re.compile(r"([0-9]{4})-[a-z0-9]+(?:-[a-z0-9]+)*\.md")
HEADING = re.compile(r"# ADR ([0-9]{4})(?::| —) \S.*")
# Repository docs use inline Markdown links and single-line reference definitions.
LINK = re.compile(r'(?:\]\(\s*|^ {0,3}\[[^\]]+\]:[ \t]*)(?:<([^>\n]+)>|([^\s)<>]+))', re.MULTILINE)
FENCE = re.compile(r"^ {0,3}(`{3,}|~{3,})(.*)$")
CODE_SPAN = re.compile(r"(?<!`)(`+)(?!`).*?(?<!`)\1(?!`)")
REMOTE = re.compile(r"^(?:[a-zA-Z][a-zA-Z0-9.+-]*:|//)")


def markdown_files(root: Path) -> list[Path]:
    # Also check new contributor files before staging. Ignore build/vendor checkouts
    # excluded by Git, even when the validator runs in a populated workspace.
    output = subprocess.check_output(
        ["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard", "--", "*.md"],
        cwd=root,
    )
    return sorted({Path(os.fsdecode(name)) for name in output.split(b"\0") if name})


def markdown_lines(body: str) -> Iterator[tuple[int, str]]:
    fence = ""
    for number, line in enumerate(body.splitlines(), 1):
        marker = FENCE.match(line)
        if fence:
            if marker and marker[1].startswith(fence) and not marker[2].strip():
                fence = ""
        elif marker:
            fence = marker[1]
        elif not line.startswith(("    ", "\t")):
            yield number, line


def section_ids(body: str) -> set[str]:
    anchors = set()
    for _, line in markdown_lines(body):
        heading = re.fullmatch(r" {0,3}#{1,6}\s+(.+?)(?:\s+#+)?\s*", line)
        if heading:
            slug = re.sub(r"[^\w -]", "", heading[1].lower()).replace(" ", "-")
            identifier = slug
            suffix = 0
            while identifier in anchors:
                suffix += 1
                identifier = f"{slug}-{suffix}"
            anchors.add(identifier)
    return anchors


def check_links(source: Path, body: str, records: dict[Path, set[str]]) -> list[str]:
    errors = []
    for line, text in markdown_lines(body):
        for match in LINK.finditer(CODE_SPAN.sub(" ", text)):
            destination = match[1] or match[2]
            if REMOTE.match(destination):
                continue
            location, _, fragment = destination.partition("#")
            path = unquote(location.partition("?")[0])
            if path.startswith("/"):
                target = PurePosixPath(posixpath.normpath(path.lstrip("/")))
            elif path:
                target = PurePosixPath(posixpath.normpath(source.parent / path))
            else:
                target = source
            mentions_adr = "adr" in PurePosixPath(path).parts and target.suffix == ".md"
            if target == ADR_DIR or (ADR_DIR not in target.parents and not mentions_adr):
                continue
            if target not in records:
                errors.append(f"{source}:{line}: unknown ADR path {destination}")
            elif fragment and unquote(fragment) not in records[target]:
                errors.append(f"{source}:{line}: unknown ADR section {destination}")
    return errors


def validate(root: Path) -> list[str]:
    errors = []
    docs = []
    seen = {}
    records = {}
    for source in markdown_files(root):
        path = root / source
        if path.resolve() != path:
            if ADR_DIR in source.parents:
                errors.append(f"{source}: expected an ADR file, found a symbolic link")
            continue
        if not path.exists():  # Unstaged deletion or rename
            continue
        docs.append(source)
        if ADR_DIR not in source.parents:
            continue
        name = FILENAME.fullmatch(source.name)
        if source.parent != ADR_DIR or not name:
            errors.append(f"{source}: expected Documentation/adr/NNNN-lowercase-slug.md")
            continue
        body = path.read_text(encoding="utf-8")
        records[source] = section_ids(body)
        number = name[1]
        if number in seen:
            errors.append(f"{source}: duplicate ADR {number} (also {seen[number]})")
        seen[number] = source
        heading = HEADING.fullmatch(body.partition("\n")[0])
        if not heading or heading[1] != number:
            errors.append(f"{source}:1: expected first heading with ADR {number} and a title")
    if not records:
        errors.append(f"{ADR_DIR}: no decision records found")
    for source in docs:
        body = (root / source).read_text(encoding="utf-8")
        errors.extend(check_links(source, body, records))
    return errors


if __name__ == "__main__":
    problems = validate(ROOT)
    if problems:
        print("\n".join(problems), file=sys.stderr)
        sys.exit(1)
    print("ADR filenames, headings, and Markdown links are valid")
