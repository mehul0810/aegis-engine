#!/usr/bin/env python3
"""Build and locally sign the exact-pin PinnedScene macOS application."""

import argparse
import plistlib
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile


RESOURCE_BUNDLES = (
    "PinnedScene_PinnedScene.bundle",
    "AegisEngine_AegisAssets.bundle",
    "AegisEngine_AegisMetal.bundle",
)


def package_app(output, jobs=None):
    package = Path(__file__).resolve().parents[1]
    build = ("swift", "build", "-c", "release", "-debug-info-format", "none", "--force-resolved-versions")
    if jobs is not None:
        build += ("--jobs", str(jobs))
    if output.exists() or output.is_symlink():
        raise FileExistsError(f"Output already exists: {output}")
    if not output.parent.is_dir():
        raise FileNotFoundError(f"Output parent does not exist: {output.parent}")

    subprocess.run(build, cwd=package, check=True)
    query = subprocess.run(
        (*build, "--show-bin-path"), cwd=package, check=True, stdout=subprocess.PIPE, text=True
    )
    products = Path(query.stdout.strip())
    with tempfile.TemporaryDirectory(prefix=".pinned-scene-", dir=output.parent) as staging:
        app = Path(staging) / "PinnedScene.app"
        contents = app / "Contents"
        macos = contents / "MacOS"
        resources = contents / "Resources"
        macos.mkdir(parents=True)
        resources.mkdir()
        shutil.copy2(products / "PinnedScene", macos / "PinnedScene")
        for name in RESOURCE_BUNDLES:
            shutil.copytree(products / name, resources / name, symlinks=True)
        with (contents / "Info.plist").open("wb") as stream:
            plistlib.dump({
                "CFBundleDevelopmentRegion": "en",
                "CFBundleExecutable": "PinnedScene",
                "CFBundleIdentifier": "org.aegisengine.pinnedscene",
                "CFBundleName": "Pinned Scene",
                "CFBundlePackageType": "APPL",
                "CFBundleShortVersionString": "1.0",
                "CFBundleVersion": "1",
                "LSMinimumSystemVersion": "14.0",
                "NSHighResolutionCapable": True,
            }, stream)
        subprocess.run(("/usr/bin/codesign", "--force", "--sign", "-", "--timestamp=none", app), check=True)
        subprocess.run(("/usr/bin/codesign", "--verify", "--strict", app), check=True)
        output.mkdir()
        try:
            app.rename(output / app.name)
        except OSError:
            output.rmdir()
            raise
    return output / app.name


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output_directory", type=Path, help="new directory for PinnedScene.app")
    parser.add_argument("--jobs", type=int, help="maximum parallel Swift build jobs")
    args = parser.parse_args()
    if args.jobs is not None and args.jobs < 1:
        parser.error("--jobs must be positive")
    if sys.platform != "darwin":
        parser.exit(1, "Packaging requires macOS.\n")
    try:
        app = package_app(args.output_directory.absolute(), args.jobs)
    except (OSError, subprocess.CalledProcessError) as exc:
        parser.exit(1, f"Packaging failed: {exc}\n")
    print(app)


if __name__ == "__main__":
    main()
