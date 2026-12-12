#!/usr/bin/env python3
"""Package PinnedScene and check the relocated app after discarding its build tree."""

import argparse
import os
import plistlib
from pathlib import Path
import signal
import shutil
import subprocess
import sys
import tempfile

from phase_runner import (
    DEFAULT_BUILD_TIMEOUT,
    DEFAULT_RELOCATION_TIMEOUT,
    DEFAULT_SIGN_TIMEOUT,
    PhaseError,
    positive_seconds,
    run_phase,
    timeout_argument,
)


def _wait_for_packager_cleanup(process):
    while True:
        try:
            return process.wait()
        except KeyboardInterrupt:
            # A second Ctrl-C must not remove staging while the packager is
            # still stopping and reaping its independently grouped phase.
            continue


def _run_packager(command, cwd):
    process = subprocess.Popen(command, cwd=cwd, start_new_session=True)
    try:
        returncode = process.wait()
    except KeyboardInterrupt:
        print(
            "Relocation interrupted; forwarding SIGINT to the consumer packager "
            "and waiting for its active phase cleanup.",
            file=sys.stderr,
            flush=True,
        )
        if process.poll() is None:
            try:
                process.send_signal(signal.SIGINT)
            except ProcessLookupError:
                pass
            except OSError as exc:
                print(
                    f"Could not forward SIGINT to the packager ({exc}); "
                    "waiting for its phase deadline and cleanup.",
                    file=sys.stderr,
                    flush=True,
                )
        returncode = _wait_for_packager_cleanup(process)
        print(
            f"Consumer packager exited with status {returncode}; "
            "its active phase cleanup is complete.",
            file=sys.stderr,
            flush=True,
        )
        raise
    if returncode != 0:
        raise subprocess.CalledProcessError(returncode, command)


def check_deployment_floor(declared, build_info):
    # Check every architecture in the signed executable independently of the plist.
    versions = [line.split()[1:] for line in build_info.splitlines()
                if line.split()[:1] == ["minos"]]
    if declared != "14.0" or not versions or any(version != [declared] for version in versions):
        raise PhaseError(f"Expected macOS 14.0 in plist and Mach-O, got {declared!r} and {versions!r}")


def check_relocation(
    output,
    *,
    build_timeout=DEFAULT_BUILD_TIMEOUT,
    sign_timeout=DEFAULT_SIGN_TIMEOUT,
    relocation_timeout=DEFAULT_RELOCATION_TIMEOUT,
):
    build_timeout = positive_seconds(build_timeout)
    sign_timeout = positive_seconds(sign_timeout)
    relocation_timeout = positive_seconds(relocation_timeout)
    sample = Path(__file__).resolve().parents[1]
    if (sample / "Sources") in (output, *output.parents):
        raise ValueError("Choose an output directory outside the sample's Sources tree")
    # Exclusively claim the destination before building. Never move a user's checkout.
    if output.exists() or output.is_symlink():
        raise FileExistsError(f"Output already exists: {output}")
    output.mkdir()
    app = output / "PinnedScene.app"
    try:
        with tempfile.TemporaryDirectory(dir=output.parent, prefix=".pinned-build-") as work:
            package = Path(work) / "consumer"
            scripts = package / "Scripts"
            scripts.mkdir(parents=True)
            for name in ("Package.swift", "Package.resolved"):
                shutil.copy2(sample / name, package / name)
            # SwiftPM resolves every declared target even for a release build.
            for name in ("Sources", "Tests"):
                shutil.copytree(sample / name, package / name)
            packager = scripts / "package-app.py"
            shutil.copy2(sample / "Scripts" / packager.name, packager)
            shutil.copy2(sample / "Scripts" / "phase_runner.py", scripts / "phase_runner.py")
            original = Path(work) / "original"
            _run_packager(
                [
                    sys.executable,
                    packager,
                    "--jobs",
                    "2",
                    "--build-timeout",
                    str(build_timeout),
                    "--sign-timeout",
                    str(sign_timeout),
                    original,
                ],
                cwd=package,
            )
            (original / app.name).rename(app)
    except BaseException:
        if not app.exists():
            output.rmdir()
        raise

    try:
        run_phase(
            "relocated app signature verification",
            ("/usr/bin/codesign", "--verify", "--strict", app),
            timeout=relocation_timeout,
        )
        executable = app / "Contents/MacOS/PinnedScene"
        build_info = run_phase(
            "relocated app deployment target",
            ("/usr/bin/xcrun", "vtool", "-show-build", executable),
            timeout=relocation_timeout,
            capture_stdout=True,
        )
        with (app / "Contents/Info.plist").open("rb") as stream:
            check_deployment_floor(plistlib.load(stream).get("LSMinimumSystemVersion"), build_info)
        with tempfile.TemporaryDirectory(prefix="pinned-runtime-") as cwd:
            # No inherited SwiftPM resource override or dynamic loader search path.
            run_phase(
                "relocated app headless smoke checks",
                [sys.executable, sample / "Scripts/check.py", executable],
                cwd=cwd,
                env={"PATH": os.defpath},
                timeout=relocation_timeout,
            )
    except PhaseError as exc:
        raise PhaseError(f"{exc}; relocated app retained at {app}") from exc
    print(f"Relocated headless checks passed: {app}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output_directory", type=Path, help="new directory for the relocated app")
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
    parser.add_argument(
        "--relocation-timeout",
        type=timeout_argument,
        default=DEFAULT_RELOCATION_TIMEOUT,
        metavar="SECONDS",
        help=f"deadline for each relocated smoke phase (default: {DEFAULT_RELOCATION_TIMEOUT:g})",
    )
    args = parser.parse_args()
    if sys.platform != "darwin":
        parser.exit(1, "Packaging requires macOS.\n")
    try:
        # Resolve the parent only: mkdir must also reject a dangling destination symlink.
        output = args.output_directory
        check_relocation(
            output.parent.resolve(strict=True) / output.name,
            build_timeout=args.build_timeout,
            sign_timeout=args.sign_timeout,
            relocation_timeout=args.relocation_timeout,
        )
    except (OSError, ValueError, PhaseError, subprocess.CalledProcessError) as exc:
        parser.exit(1, f"Relocation check failed: {exc}\n")


if __name__ == "__main__":
    main()
