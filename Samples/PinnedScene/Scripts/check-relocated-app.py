#!/usr/bin/env python3
"""Package PinnedScene and check the relocated app after discarding its build tree."""

import argparse
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile


def check_relocation(output):
    sample = Path(__file__).resolve().parents[1]
    if (sample / "Sources") in (output, *output.parents):
        raise ValueError("Choose an output directory outside the sample's Sources tree")
    # Exclusively claim the destination before building. Never move a user's checkout.
    output.mkdir()
    app = output / "PinnedScene.app"
    try:
        with tempfile.TemporaryDirectory(dir=output.parent, prefix=".pinned-build-") as work:
            package = Path(work) / "consumer"
            scripts = package / "Scripts"
            scripts.mkdir(parents=True)
            for name in ("Package.swift", "Package.resolved"):
                shutil.copy2(sample / name, package / name)
            shutil.copytree(sample / "Sources", package / "Sources")
            packager = scripts / "package-app.py"
            shutil.copy2(sample / "Scripts" / packager.name, packager)
            original = Path(work) / "original"
            subprocess.run([sys.executable, packager, "--jobs", "2", original], check=True)
            (original / app.name).rename(app)
    except BaseException:
        if not app.exists():
            output.rmdir()
        raise

    subprocess.run(["/usr/bin/codesign", "--verify", "--strict", app], check=True)
    with tempfile.TemporaryDirectory(prefix="pinned-runtime-") as cwd:
        # No inherited SwiftPM resource override or dynamic loader search path.
        subprocess.run([sys.executable, sample / "Scripts/check.py", app / "Contents/MacOS/PinnedScene"],
                       cwd=cwd, env={"PATH": os.defpath}, check=True)
    print(f"Relocated headless checks passed: {app}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output_directory", type=Path, help="new directory for the relocated app")
    args = parser.parse_args()
    if sys.platform != "darwin":
        parser.exit(1, "Packaging requires macOS.\n")
    try:
        # Resolve the parent only: mkdir must also reject a dangling destination symlink.
        output = args.output_directory
        check_relocation(output.parent.resolve(strict=True) / output.name)
    except (OSError, ValueError, subprocess.CalledProcessError) as exc:
        parser.exit(1, f"Relocation check failed: {exc}\n")


if __name__ == "__main__":
    main()
