#!/usr/bin/env python3
"""Check phase deadlines, child cleanup, and safe starter-app destinations."""

import importlib.util
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[1]
PACKAGING_SCRIPTS = ROOT / "Samples" / "PinnedScene" / "Scripts"
sys.path.insert(0, str(PACKAGING_SCRIPTS))

from phase_runner import PhaseError, PhaseTimeout, positive_seconds, run_phase  # noqa: E402


def load_script(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"Could not load {path}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


PACKAGER = load_script("pinned_scene_packager", PACKAGING_SCRIPTS / "package-app.py")
RELOCATOR = load_script("pinned_scene_relocator", PACKAGING_SCRIPTS / "check-relocated-app.py")


class PinnedScenePackagingTests(unittest.TestCase):
    def test_deadline_stops_a_real_stalled_child_and_reports_the_phase(self):
        with tempfile.TemporaryDirectory() as temporary:
            pid_file = Path(temporary) / "child.pid"
            child = (
                "import os,pathlib,sys,time; "
                "pathlib.Path(sys.argv[1]).write_text(str(os.getpid())); "
                "time.sleep(30)"
            )
            started = time.monotonic()
            with self.assertRaises(PhaseTimeout) as raised:
                run_phase(
                    "mock release build",
                    [sys.executable, "-c", child, pid_file],
                    cwd=temporary,
                    timeout=0.1,
                )
            elapsed = time.monotonic() - started

            child_pid = int(pid_file.read_text(encoding="utf-8"))
            self.assertLess(elapsed, 2.0)
            self.assertEqual(raised.exception.phase, "mock release build")
            self.assertIn("cwd=", str(raised.exception))
            self.assertIn("command=", str(raised.exception))
            with self.assertRaises(ProcessLookupError):
                os.kill(child_pid, 0)

    def test_timed_out_build_does_not_create_a_package_destination(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            output = root / "new-app"
            pid_file = root / "child.pid"
            child = (
                "import os,pathlib,sys,time; "
                "pathlib.Path(sys.argv[1]).write_text(str(os.getpid())); "
                "time.sleep(30)"
            )

            def stalled_build(phase, command, *, cwd, timeout, **kwargs):
                return run_phase(
                    "release build",
                    [sys.executable, "-c", child, pid_file],
                    cwd=cwd,
                    timeout=0.1,
                )

            with patch.object(PACKAGER, "run_phase", side_effect=stalled_build):
                with self.assertRaises(PhaseTimeout):
                    PACKAGER.package_app(output, build_timeout=0.1)

            self.assertFalse(output.exists())
            with self.assertRaises(ProcessLookupError):
                os.kill(int(pid_file.read_text(encoding="utf-8")), 0)

    def test_keyboard_interrupt_stops_a_real_stalled_child(self):
        with tempfile.TemporaryDirectory() as temporary:
            pid_file = Path(temporary) / "child.pid"
            child = (
                "import os,pathlib,sys,time; "
                "pathlib.Path(sys.argv[1]).write_text(str(os.getpid())); "
                "time.sleep(30)"
            )
            harness = (
                "import sys; sys.path.insert(0, sys.argv[1]); "
                "from phase_runner import run_phase; "
                f"run_phase('interrupted mock build', "
                f"[sys.executable, '-c', {child!r}, sys.argv[2]], timeout=30)"
            )
            process = subprocess.Popen(
                [sys.executable, "-c", harness, str(PACKAGING_SCRIPTS), str(pid_file)],
                cwd=temporary,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                start_new_session=True,
            )
            deadline = time.monotonic() + 3.0
            while not pid_file.exists() and process.poll() is None and time.monotonic() < deadline:
                time.sleep(0.01)
            if not pid_file.exists():
                _, stderr = process.communicate(timeout=1.0)
                self.fail(f"the stalled child did not start: {stderr}")

            os.kill(process.pid, signal.SIGINT)
            try:
                _, stderr = process.communicate(timeout=3.0)
            except subprocess.TimeoutExpired:
                try:
                    os.kill(int(pid_file.read_text(encoding="utf-8")), signal.SIGKILL)
                except ProcessLookupError:
                    pass
                try:
                    os.killpg(process.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                process.wait(timeout=2.0)
                self.fail("the interrupted phase process did not return")

            self.assertNotEqual(process.returncode, 0)
            self.assertIn("Interrupted interrupted mock build", stderr)
            self.assertIn("stopped child process group", stderr)
            with self.assertRaises(ProcessLookupError):
                os.kill(int(pid_file.read_text(encoding="utf-8")), 0)

    def test_existing_packaging_destination_is_preserved_without_starting_a_phase(self):
        with tempfile.TemporaryDirectory() as temporary:
            output = Path(temporary) / "existing-app"
            marker = output / "PinnedScene.app" / "Contents" / "Info.plist"
            marker.parent.mkdir(parents=True)
            marker.write_bytes(b"existing valid app")

            with patch.object(PACKAGER, "run_phase", side_effect=AssertionError("phase started")):
                with self.assertRaisesRegex(FileExistsError, "Output already exists"):
                    PACKAGER.package_app(output)

            self.assertEqual(marker.read_bytes(), b"existing valid app")

    def test_existing_relocation_destination_is_preserved(self):
        with tempfile.TemporaryDirectory() as temporary:
            output = Path(temporary) / "existing-relocation"
            marker = output / "PinnedScene.app" / "Contents" / "Info.plist"
            marker.parent.mkdir(parents=True)
            marker.write_bytes(b"existing valid app")

            with self.assertRaisesRegex(FileExistsError, "Output already exists"):
                RELOCATOR.check_relocation(output)

            self.assertEqual(marker.read_bytes(), b"existing valid app")

    def test_failed_relocation_packaging_removes_only_its_empty_destination(self):
        with tempfile.TemporaryDirectory() as temporary:
            output = Path(temporary) / "new-relocation"
            failure = subprocess.CalledProcessError(1, ["mock-packager"])
            with patch.object(RELOCATOR.subprocess, "run", side_effect=failure):
                with self.assertRaises(subprocess.CalledProcessError):
                    RELOCATOR.check_relocation(output)

            self.assertFalse(output.exists())

    def test_relocated_app_is_retained_when_a_post_move_check_fails(self):
        with tempfile.TemporaryDirectory() as temporary:
            output = Path(temporary) / "new-relocation"
            marker_content = b"signed app available for inspection"

            def make_packaged_app(command, *, cwd, check):
                original = Path(command[-1])
                marker = original / "PinnedScene.app" / "Contents" / "Info.plist"
                marker.parent.mkdir(parents=True)
                marker.write_bytes(marker_content)

            with patch.object(RELOCATOR.subprocess, "run", side_effect=make_packaged_app):
                with patch.object(RELOCATOR, "run_phase", side_effect=PhaseError("mock smoke failure")):
                    with self.assertRaisesRegex(PhaseError, "relocated app retained at"):
                        RELOCATOR.check_relocation(output)

            self.assertEqual(
                (output / "PinnedScene.app" / "Contents" / "Info.plist").read_bytes(),
                marker_content,
            )

    def test_timeouts_must_be_positive_and_finite(self):
        for invalid in ("0", "-0.1", "nan", "inf", "not-a-number"):
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                positive_seconds(invalid)
        self.assertEqual(positive_seconds("0.5"), 0.5)


if __name__ == "__main__":
    unittest.main()
