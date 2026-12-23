#!/usr/bin/env python3
"""Check phase deadlines, child cleanup, and safe starter-app destinations."""

import hashlib
import importlib.util
import json
import os
from pathlib import Path
import plistlib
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

import phase_runner  # noqa: E402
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
    def test_changed_or_linked_control_inputs_stop_before_build(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            sample = root / "consumer"
            sample.mkdir()
            lock = sample / "Package.resolved"
            reviewed = PACKAGING_SCRIPTS.parent / lock.name
            good = reviewed.read_bytes()
            wrong = json.loads(good)
            wrong["pins"][0]["state"]["revision"] = "f" * 40
            with patch.object(PACKAGER, "__file__", str(sample / "Scripts/package-app.py")), \
                    patch.object(PACKAGER, "run_phase", side_effect=AssertionError("build ran")):
                output = root / "out"
                for data in (b"{", b'{"pins":null}', json.dumps(wrong).encode(), b"a" * 1048577):
                    lock.write_bytes(data)
                    with self.assertRaises(PhaseError):
                        PACKAGER.package_app(output)
                lock.unlink()
                lock.symlink_to(reviewed)
                with self.assertRaises(OSError):
                    PACKAGER.package_app(output)
                lock.unlink()
                lock.write_bytes(good)
                (sample / "Package.swift").write_bytes(b"fixture")
                (sample / "Sources").symlink_to(PACKAGING_SCRIPTS.parent / "Sources", target_is_directory=True)
                with self.assertRaises(OSError):
                    PACKAGER.package_app(output)
                (sample / "Scripts").symlink_to(PACKAGING_SCRIPTS, target_is_directory=True)
                with self.assertRaises(OSError):
                    RELOCATOR.control_input(sample, "phase_runner.py", scripts=True)
                self.assertFalse(output.exists())

    def test_current_source_fixtures_and_lock_are_accepted(self):
        sample = PACKAGING_SCRIPTS.parent
        self.assertEqual(PACKAGER.control_input(sample, "Package.resolved"), (sample / "Package.resolved").read_bytes())
        expected = PACKAGER.expected_resources(sample)
        self.assertEqual(len(expected), 7)
        for fixture in (sample / "Sources/PinnedScene/Fixtures").iterdir():
            self.assertEqual(expected[f"PinnedScene_PinnedScene.bundle/Fixtures/{fixture.name}"],
                             hashlib.sha256(fixture.read_bytes()).hexdigest())

    def build_products(self, root):
        products = root / "products"
        products.mkdir()
        (products / "PinnedScene").write_bytes(b"local executable")
        for name in PACKAGER.RESOURCE_BUNDLES:
            bundle = products / name / "Contents"
            bundle.mkdir(parents=True)
            (bundle / "Info.plist").write_bytes(plistlib.dumps({"CFBundlePackageType": "BNDL"}))
            (bundle / "Resources").mkdir()
        return products

    def test_rejects_invalid_build_inputs_before_signing_then_recovers(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            products = self.build_products(root)
            directory = products / PACKAGER.RESOURCE_BUNDLES[0] / "Contents/Resources"
            shader = directory / "a.metal"
            shader.write_bytes(b"shader")
            output = root / "out"
            expected = {f"{PACKAGER.RESOURCE_BUNDLES[0]}/a.metal": hashlib.sha256(b"shader").hexdigest()}
            for name in PACKAGER.RESOURCE_BUNDLES[1:]:
                control = products / name / "Contents/Resources/b"
                control.write_bytes(b"b")
                expected[f"{name}/b"] = hashlib.sha256(b"b").hexdigest()

            def refuse():
                with patch.object(PACKAGER, "run_phase", return_value=str(products)) as phases:
                    with self.assertRaises((PhaseError, OSError)):
                        PACKAGER.package_app(output)
                    self.assertFalse(output.exists())
                    self.assertNotIn("app signing", [call.args[0] for call in phases.call_args_list])

            with patch.object(PACKAGER, "expected_resources", return_value=expected):
                shader.write_bytes(b"stale")
                refuse()
                shader.unlink()
                refuse()
                shader.write_bytes(b"shader")
                extra = directory / "extra"
                extra.write_bytes(b"extra")
                refuse()
                extra.unlink()
                shader.rename(root / "outside")
                shader.symlink_to(root / "outside")
                refuse()
                shader.unlink()
                os.mkfifo(shader)
                refuse()
                shader.unlink()
                (root / "outside").rename(shader)
                directory.rename(root / "external")
                directory.symlink_to(root / "external", target_is_directory=True)
                refuse()
                directory.unlink()
                (root / "external").rename(directory)
                binary = products / "PinnedScene"
                binary.rename(root / "external-executable")
                binary.symlink_to(root / "external-executable")
                refuse()
                binary.unlink()
                (root / "external-executable").rename(binary)
                with patch.object(PACKAGER, "run_phase", return_value=str(products)):
                    app = PACKAGER.package_app(output)
                self.assertEqual((app / "Contents/Resources" / shader.relative_to(products)).read_bytes(), b"shader")

    def test_resource_manifest_bounds_traversal_and_rejects_special_inputs(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "a").write_bytes(b"12")
            (root / "b").write_bytes(b"34")
            with patch("package_inputs.MAX_BYTES", 3), self.assertRaises(PhaseError):
                RELOCATOR.resource_manifest(root)
            with patch("package_inputs.MAX_ENTRIES", 1), self.assertRaises(PhaseError):
                RELOCATOR.resource_manifest(root)
            (root / Path(*(["nested"] * 17))).mkdir(parents=True)
            with self.assertRaises(PhaseError):
                RELOCATOR.resource_manifest(root)

    def test_verify_preserves_flat_bundle_support_and_rejects_aliases(self):
        bundle = PACKAGER.RESOURCE_BUNDLES[0]
        expected = {f"{bundle}/example": "digest"}
        PACKAGER.verify_resources(expected, expected)
        mixed = {**expected, f"{bundle}/Contents/Resources/example": "digest"}
        with self.assertRaises(PhaseError):
            PACKAGER.verify_resources(mixed, expected)

    def test_resource_manifest_tracks_bytes_and_rejects_links(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            with self.assertRaises(PhaseError):
                RELOCATOR.resource_manifest(root)
            (root / "fixture.bundle").mkdir()
            resource = root / "fixture.bundle" / "test"
            resource.write_bytes(b"abc")
            self.assertEqual(RELOCATOR.resource_manifest(root), {
                "fixture.bundle/test": "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
            })
            (root / "link").symlink_to(resource)
            with self.assertRaises(PhaseError):
                RELOCATOR.resource_manifest(root)

    def test_deadline_stops_a_real_stalled_child_and_reports_the_phase(self):
        with tempfile.TemporaryDirectory() as temporary:
            spawned = []
            popen = subprocess.Popen
            def track(*args, **kwargs):
                self.assertTrue(kwargs.get("start_new_session"))
                spawned.append(popen(*args, **kwargs))
                return spawned[-1]
            started = time.monotonic()
            try:
                with patch.object(phase_runner.subprocess, "Popen", side_effect=track):
                    with self.assertRaises(PhaseTimeout) as raised:
                        run_phase("mock release build", ["/bin/sleep", "30"], cwd=temporary, timeout=0.1)
                elapsed = time.monotonic() - started
                self.assertEqual(len(spawned), 1)
                self.assertLess(elapsed, 2.0)
                self.assertEqual(raised.exception.phase, "mock release build")
                self.assertIn("cwd=", str(raised.exception))
                self.assertIn("command=", str(raised.exception))
                self.assertIn(spawned[0].returncode, (-signal.SIGTERM, -signal.SIGKILL))
                with self.assertRaises(ProcessLookupError):
                    os.kill(spawned[0].pid, 0)
            finally:
                for process in spawned:
                    if process.poll() is None:
                        try:
                            os.killpg(process.pid, signal.SIGKILL)
                        except ProcessLookupError:
                            pass
                        process.wait()

    def test_timed_out_build_does_not_create_a_package_destination(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            output = root / "new-app"
            spawned = []
            popen = subprocess.Popen
            def track(*args, **kwargs):
                self.assertTrue(kwargs.get("start_new_session"))
                spawned.append(popen(*args, **kwargs))
                return spawned[-1]

            def stalled_build(phase, command, *, cwd, timeout, **kwargs):
                self.assertEqual(phase, "release build")
                self.assertEqual(timeout, 0.1)
                return run_phase(phase, ["/bin/sleep", "30"], cwd=cwd, timeout=timeout)

            try:
                with patch.object(PACKAGER, "run_phase", side_effect=stalled_build), \
                     patch.object(phase_runner.subprocess, "Popen", side_effect=track):
                    with self.assertRaises(PhaseTimeout):
                        PACKAGER.package_app(output, build_timeout=0.1)
                self.assertFalse(output.exists())
                self.assertEqual(len(spawned), 1)
                self.assertIn(spawned[0].returncode, (-signal.SIGTERM, -signal.SIGKILL))
                with self.assertRaises(ProcessLookupError):
                    os.kill(spawned[0].pid, 0)
            finally:
                for process in spawned:
                    if process.poll() is None:
                        try:
                            os.killpg(process.pid, signal.SIGKILL)
                        except ProcessLookupError:
                            pass
                        process.wait()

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

    def test_outer_relocation_interrupt_waits_for_build_tree_cleanup(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            existing_app = root / "existing-relocation" / "PinnedScene.app"
            existing_marker = existing_app / "Contents" / "Info.plist"
            existing_marker.parent.mkdir(parents=True)
            existing_content = b"pre-existing valid app"
            existing_marker.write_bytes(existing_content)

            fake_bin = root / "fake-bin"
            fake_bin.mkdir()
            marker_dir = root / "fake-build"
            marker_dir.mkdir()
            swift = fake_bin / "swift"
            child_code = (
                "import os,pathlib,sys,time; "
                "pathlib.Path(sys.argv[1]).write_text(str(os.getpid())); "
                "time.sleep(30)"
            )
            swift.write_text(
                f"#!{sys.executable}\n"
                "import os, pathlib, subprocess, sys, time\n"
                "root = pathlib.Path(os.environ['ISSUE62_FAKE_BUILD_MARKERS'])\n"
                f"child = {child_code!r}\n"
                "subprocess.Popen([sys.executable, '-c', child, str(root / 'grandchild.pid')])\n"
                "(root / 'build.pid').write_text(str(os.getpid()))\n"
                "time.sleep(30)\n",
                encoding="utf-8",
            )
            swift.chmod(0o755)
            env = os.environ.copy()
            env["PATH"] = f"{fake_bin}{os.pathsep}/usr/bin:/bin"
            env["ISSUE62_FAKE_BUILD_MARKERS"] = str(marker_dir)
            output = root / "new-relocation"
            checker = PACKAGING_SCRIPTS / "check-relocated-app.py"
            outer = subprocess.Popen(
                [sys.executable, checker, output],
                cwd=root,
                env=env,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                start_new_session=True,
            )

            def stop_test_processes():
                for pid_path in (marker_dir / "build.pid", marker_dir / "grandchild.pid"):
                    if pid_path.exists():
                        try:
                            os.kill(int(pid_path.read_text(encoding="utf-8")), signal.SIGKILL)
                        except ProcessLookupError:
                            pass
                if outer.poll() is None:
                    try:
                        os.kill(outer.pid, signal.SIGINT)
                        outer.wait(timeout=2.0)
                    except (ProcessLookupError, subprocess.TimeoutExpired):
                        try:
                            os.killpg(outer.pid, signal.SIGKILL)
                        except (ProcessLookupError, PermissionError):
                            pass
                        outer.wait(timeout=2.0)

            deadline = time.monotonic() + 5.0
            try:
                build_pid_path = marker_dir / "build.pid"
                grandchild_pid_path = marker_dir / "grandchild.pid"
                while (
                    not (build_pid_path.exists() and grandchild_pid_path.exists())
                    and outer.poll() is None
                    and time.monotonic() < deadline
                ):
                    time.sleep(0.01)
                if not (build_pid_path.exists() and grandchild_pid_path.exists()):
                    _, stderr = outer.communicate(timeout=1.0)
                    self.fail(f"fake build did not reach its stalled phase: {stderr}")

                child_pid = int(build_pid_path.read_text(encoding="utf-8"))
                grandchild_pid = int(grandchild_pid_path.read_text(encoding="utf-8"))
                os.kill(outer.pid, signal.SIGINT)
                try:
                    _, stderr = outer.communicate(timeout=5.0)
                except subprocess.TimeoutExpired:
                    self.fail("outer checker did not wait for packager cleanup")

                self.assertNotEqual(outer.returncode, 0)
                self.assertIn("forwarding SIGINT to the consumer packager", stderr)
                self.assertIn("Interrupted release build", stderr)
                self.assertIn("stopped child process group", stderr)
                self.assertFalse(output.exists())
                self.assertEqual(existing_marker.read_bytes(), existing_content)
                self.assertEqual(list(root.glob(".pinned-build-*")), [])
                for pid in (child_pid, grandchild_pid):
                    process_deadline = time.monotonic() + 2.0
                    while time.monotonic() < process_deadline:
                        try:
                            os.kill(pid, 0)
                        except ProcessLookupError:
                            break
                        time.sleep(0.01)
                    else:
                        self.fail(f"process {pid} survived outer relocation interruption")
            finally:
                stop_test_processes()

    def test_game_metadata_is_written_before_signing_without_raising_the_os_floor(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            products = self.build_products(root)

            expected = {}
            for name in PACKAGER.RESOURCE_BUNDLES:
                (products / name / "Contents/Resources/example").write_bytes(b"data")
                expected[f"{name}/example"] = hashlib.sha256(b"data").hexdigest()

            def staged_phase(phase, command, **kwargs):
                if phase == "release build product lookup":
                    return str(products)
                if phase == "app signing":
                    with (command[-1] / "Contents" / "Info.plist").open("rb") as stream:
                        info = plistlib.load(stream)
                    self.assertEqual(info["LSApplicationCategoryType"], "public.app-category.games")
                    self.assertIs(info["LSSupportsGameMode"], True)
                    self.assertEqual(info["LSMinimumSystemVersion"], "14.0")
                    self.assertEqual(info["CFBundleExecutable"], "PinnedScene")

            with patch.object(PACKAGER, "expected_resources", return_value=expected), \
                    patch.object(PACKAGER, "run_phase", side_effect=staged_phase) as run:
                app = PACKAGER.package_app(root / "package")
            self.assertEqual([call.args[0] for call in run.call_args_list], [
                "release build", "release build product lookup", "app signing",
                "app signature verification",
            ])
            with (app / "Contents" / "Info.plist").open("rb") as stream:
                self.assertIs(plistlib.load(stream)["LSSupportsGameMode"], True)

    def test_offscreen_readback_requires_mesh_visibility_and_reset(self):
        good = dict(completedChangesSnapshot=True, resetRestoresSnapshot=True,
                    completionChangesPixels=True, resetRestoresPixels=True,
                    firstMeshInitialChangedPixels=80, firstMeshReachedChangedPixels=256 * 256)
        self.assertEqual(RELOCATOR.verify_readback(json.dumps(dict(good, extra="ignored"))), good)
        for key in good:
            partial = good.copy()
            del partial[key]
            with self.subTest(missing=key), self.assertRaises(PhaseError):
                RELOCATOR.verify_readback(json.dumps(partial))
            for bad in ([False, 1] if type(good[key]) is bool else [True, 0, 65537]):
                with self.subTest(field=key, value=bad), self.assertRaises(PhaseError):
                    RELOCATOR.verify_readback(json.dumps({**good, key: bad}))
        for raw in ["[]", "{", " " * 16385 + json.dumps(good),
                    '{"resetRestoresPixels":false,' + json.dumps(good)[1:]]:
            with self.assertRaises(PhaseError):
                RELOCATOR.verify_readback(raw)

    def test_relocation_checks_macho_and_declared_floor(self):
        RELOCATOR.check_deployment_floor("14.0", "    minos 14.0\n sdk 27.0")
        for declared, info in [("14.0", "sdk 14.0"), ("14.0", "minos 14.0\nminos 26.0"),
                               ("26.0", "minos 26.0"), (None, "minos 14.0")]:
            with self.subTest(declared=declared, info=info), self.assertRaises(PhaseError):
                RELOCATOR.check_deployment_floor(declared, info)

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
            with patch.object(RELOCATOR, "_run_packager", side_effect=failure):
                with self.assertRaises(subprocess.CalledProcessError):
                    RELOCATOR.check_relocation(output)

            self.assertFalse(output.exists())

    def test_relocated_app_is_retained_when_a_post_move_check_fails(self):
        with tempfile.TemporaryDirectory() as temporary:
            output = Path(temporary) / "new-relocation"
            marker_content = b"signed app available for inspection"

            def make_packaged_app(command, *, cwd):
                self.assertTrue((cwd / "Tests/PinnedSceneGameTests/PanelChallengeStateTests.swift").is_file())
                original = Path(command[-1])
                marker = original / "PinnedScene.app" / "Contents" / "Info.plist"
                marker.parent.mkdir(parents=True)
                marker.write_bytes(marker_content)

            with patch.object(RELOCATOR, "_run_packager", side_effect=make_packaged_app):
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
