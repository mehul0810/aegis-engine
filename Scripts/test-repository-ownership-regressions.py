#!/usr/bin/env python3
"""Exercise the documented ownership-check CLI against stale and broken fixtures."""

from __future__ import annotations

import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile


ROOT = Path(__file__).resolve().parents[1]
CHECKER = ROOT / "Scripts/test-repository-ownership.py"


def run(command: list[str], cwd: Path, *, env: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
    return subprocess.run(command, cwd=cwd, check=False, capture_output=True, text=True, env=env)


def write_package_dump(path: Path, target_name: str = "AegisCore") -> None:
    path.write_text(json.dumps({
        "targets": [{"name": target_name, "type": "regular", "path": "Sources/Core", "resources": []}],
        "products": [{"name": "AegisCore", "type": {"library": ["automatic"]}, "targets": [target_name]}],
    }), encoding="utf-8")


def create_fixture(root: Path, *, with_placeholder: bool = False) -> tuple[Path, dict[str, str]]:
    (root / "Scripts").mkdir(parents=True)
    (root / "Documentation/development").mkdir(parents=True)
    (root / "Sources/Core").mkdir(parents=True)
    shutil.copyfile(CHECKER, root / "Scripts/test-repository-ownership.py")

    metadata: dict = {
        "schemaVersion": 1,
        "targetSummaries": {"AegisCore": "Core module."},
        "workflows": [],
        "emptyDirectoryOverrides": {},
    }
    if with_placeholder:
        metadata["emptyDirectoryOverrides"]["Sources/Input"] = {
            "status": "Implemented elsewhere",
            "entry": "Sources/Core/ActionInput.swift",
            "notes": "The input types live in Core.",
        }
        (root / "Sources/Input").mkdir(parents=True)
        (root / "Sources/Input/.gitkeep").write_text("", encoding="utf-8")
        (root / "Sources/Core/ActionInput.swift").write_text("// fixture\n", encoding="utf-8")

    (root / "Documentation/development/repository-map.json").write_text(
        json.dumps(metadata, indent=2) + "\n", encoding="utf-8"
    )
    (root / "Documentation/development/capability-index.json").write_text("{}\n", encoding="utf-8")
    (root / "README.md").write_text("# Fixture README\n", encoding="utf-8")
    (root / "ARCHITECTURE.md").write_text("# Fixture architecture\n", encoding="utf-8")
    (root / "Documentation/development/repository-and-stack.md").write_text(
        "# Fixture stack\n", encoding="utf-8"
    )
    (root / "Package.swift").write_text("// SwiftPM output is controlled by the fixture executable.\n", encoding="utf-8")

    bin_dir = root / "fixture-bin"
    bin_dir.mkdir()
    swift = bin_dir / "swift"
    swift.write_text("#!/bin/sh\ncat \"$AEGIS_FIXTURE_PACKAGE_DUMP\"\n", encoding="utf-8")
    swift.chmod(0o755)
    package_dump = root / "package-dump.json"
    write_package_dump(package_dump)

    init = run(["git", "init", "-q"], root)
    if init.returncode != 0:
        raise AssertionError(init.stderr)
    if with_placeholder:
        add = run(["git", "add", "Sources/Input/.gitkeep"], root)
        if add.returncode != 0:
            raise AssertionError(add.stderr)

    env = os.environ.copy()
    env["PATH"] = str(bin_dir) + os.pathsep + env.get("PATH", "")
    env["AEGIS_FIXTURE_PACKAGE_DUMP"] = str(package_dump)
    return package_dump, env


def invoke(root: Path, *arguments: str, env: dict[str, str]) -> subprocess.CompletedProcess[str]:
    return run([sys.executable, "Scripts/test-repository-ownership.py", *arguments], root, env=env)


def require_success(result: subprocess.CompletedProcess[str], label: str) -> None:
    if result.returncode != 0:
        raise AssertionError(f"{label} failed ({result.returncode}):\n{result.stdout}\n{result.stderr}")


def require_failure(result: subprocess.CompletedProcess[str], text: str, label: str) -> None:
    combined = result.stdout + result.stderr
    if result.returncode == 0 or text not in combined:
        raise AssertionError(f"{label} did not fail as expected:\n{combined}")


def main() -> int:
    with tempfile.TemporaryDirectory(prefix="aegis-repository-map-regressions-") as temporary:
        root = Path(temporary) / "stale-target"
        root.mkdir()
        package_dump, env = create_fixture(root)
        require_success(invoke(root, "--write", env=env), "baseline generation")

        write_package_dump(package_dump, "AegisCoreRenamed")
        require_failure(invoke(root, "--check", env=env), "target inventory changed", "stale target check")

        write_package_dump(package_dump)
        (root / "README.md").write_text("[missing](missing-doc.md)\n", encoding="utf-8")
        require_failure(invoke(root, "--check", env=env), "missing local link target", "broken documentation link check")

    with tempfile.TemporaryDirectory(prefix="aegis-repository-map-untracked-") as temporary:
        root = Path(temporary) / "tracked-placeholder"
        root.mkdir()
        _, env = create_fixture(root, with_placeholder=True)
        (root / "Sources/Input/local-note.txt").write_text("untracked local file\n", encoding="utf-8")
        require_success(invoke(root, "--write", env=env), "tracked-placeholder generation with an untracked file")
        require_success(invoke(root, "--check", env=env), "tracked-placeholder check with an untracked file")

    print("Passed caller-facing regressions for stale targets, broken local links, and untracked placeholder files.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
