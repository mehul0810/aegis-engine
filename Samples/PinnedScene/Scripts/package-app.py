#!/usr/bin/env python3
"""Build and locally sign the exact-pin PinnedScene macOS application."""

import argparse
import plistlib
from pathlib import Path
import sys
import tempfile

from package_inputs import (
    RESOURCE_BUNDLES, control_input, expected_resources, resource_manifest, stage_executable, verify_resources,
)
from phase_runner import (
    DEFAULT_BUILD_TIMEOUT,
    DEFAULT_SIGN_TIMEOUT,
    PhaseError,
    positive_seconds,
    run_phase,
    timeout_argument,
)


def package_app(
    output,
    jobs=None,
    *,
    build_timeout=DEFAULT_BUILD_TIMEOUT,
    sign_timeout=DEFAULT_SIGN_TIMEOUT,
):
    package = Path(__file__).resolve().parents[1]
    build = ("swift", "build", "-c", "release", "-debug-info-format", "none", "--force-resolved-versions")
    if jobs is not None:
        build += ("--jobs", str(jobs))
    if output.exists() or output.is_symlink():
        raise FileExistsError(f"Output already exists: {output}")
    if not output.parent.is_dir():
        raise FileNotFoundError(f"Output parent does not exist: {output.parent}")
    build_timeout = positive_seconds(build_timeout)
    sign_timeout = positive_seconds(sign_timeout)

    control_input(package, "Package.resolved")
    control_input(package, "Package.swift")
    expected = expected_resources(package)
    run_phase("release build", build, cwd=package, timeout=build_timeout)
    products_path = run_phase(
        "release build product lookup",
        (*build, "--show-bin-path"),
        cwd=package,
        timeout=build_timeout,
        capture_stdout=True,
    )
    products = Path(products_path.strip())
    control_input(package, "Package.resolved")
    with tempfile.TemporaryDirectory(prefix=".pinned-scene-", dir=output.parent) as staging:
        app = Path(staging) / "PinnedScene.app"
        contents = app / "Contents"
        macos = contents / "MacOS"
        resources = contents / "Resources"
        macos.mkdir(parents=True)
        resources.mkdir()
        stage_executable(products, macos / "PinnedScene")
        staged = resource_manifest(products, destination=resources, names=RESOURCE_BUNDLES)
        verify_resources(staged, expected)
        with (contents / "Info.plist").open("wb") as stream:
            plistlib.dump({
                "CFBundleDevelopmentRegion": "en",
                "CFBundleExecutable": "PinnedScene",
                "CFBundleIdentifier": "org.aegisengine.pinnedscene",
                "CFBundleName": "Pinned Scene",
                "CFBundlePackageType": "APPL",
                "CFBundleShortVersionString": "1.0",
                "CFBundleVersion": "1",
                "LSApplicationCategoryType": "public.app-category.games",
                "LSMinimumSystemVersion": "14.0",
                "LSSupportsGameMode": True,
                "NSHighResolutionCapable": True,
            }, stream)
        run_phase(
            "app signing",
            ("/usr/bin/codesign", "--force", "--sign", "-", "--timestamp=none", app),
            timeout=sign_timeout,
        )
        run_phase(
            "app signature verification",
            ("/usr/bin/codesign", "--verify", "--strict", app),
            timeout=sign_timeout,
        )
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
    parser.add_argument(
        "--build-timeout",
        type=timeout_argument,
        default=DEFAULT_BUILD_TIMEOUT,
        metavar="SECONDS",
        help=f"deadline for each Swift build phase (default: {DEFAULT_BUILD_TIMEOUT:g})",
    )
    parser.add_argument(
        "--sign-timeout",
        type=timeout_argument,
        default=DEFAULT_SIGN_TIMEOUT,
        metavar="SECONDS",
        help=f"deadline for each signing or signature-verification phase (default: {DEFAULT_SIGN_TIMEOUT:g})",
    )
    args = parser.parse_args()
    if args.jobs is not None and args.jobs < 1:
        parser.error("--jobs must be positive")
    if sys.platform != "darwin":
        parser.exit(1, "Packaging requires macOS.\n")
    try:
        app = package_app(
            args.output_directory.absolute(),
            args.jobs,
            build_timeout=args.build_timeout,
            sign_timeout=args.sign_timeout,
        )
    except (OSError, PhaseError) as exc:
        parser.exit(1, f"Packaging failed: {exc}\n")
    print(app)


if __name__ == "__main__":
    main()
