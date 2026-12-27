"""Portable controls for the local native suite. These never execute native commands."""
import contextlib
import importlib.util
import io
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch


spec = importlib.util.spec_from_file_location("mac_suite", Path(__file__).with_name("verify-macos.py"))
suite = importlib.util.module_from_spec(spec)
spec.loader.exec_module(suite)
REVISION = "e" * 40
CAPABILITY = dict(schemaVersion=1, status="supported", deviceName="Fixture",
                  dimensionControls={"640x360": "accepted", "384x216": "accepted", "400x200": "rejected"})


class NativeChecks(unittest.TestCase):
    def test_only_explicit_metalfx_unavailability_skips_pilot(self):
        self.assertTrue(suite.check_metalfx(json.dumps(CAPABILITY)))
        for reason in ("metal_device_unavailable", "metalfx_temporal_scaler_not_supported",
                       "reactive_mask_api_requires_macos_14_4"):
            with contextlib.redirect_stdout(io.StringIO()) as output:
                self.assertFalse(suite.check_metalfx(json.dumps(dict(CAPABILITY, status="unsupported", reason=reason))))
            self.assertIn("SKIP", output.getvalue())
        for change in (dict(status="unsupported"), dict(status="unsupported", reason="timeout"),
                       dict(schemaVersion=True), dict(dimensionControls={}), dict(deviceName=""),
                       dict(reason="unexpected")):
            with self.subTest(change=change), self.assertRaises(ValueError):
                suite.check_metalfx(json.dumps(dict(CAPABILITY, **change)))

    def test_native_commands_retain_hardware_and_revision_checks(self):
        calls = []
        compiled = []

        def record(*command, **options):
            if command[:2] == ("swift", "test") and "--sanitize=address" not in command:
                compiled.append(options["env"]["AEGIS_TEST_PRODUCTION_METALLIB"])
            calls.append(tuple(map(str, command)))
            if "--show-bin-path" in command:
                return str(products)
            if "--metalfx-capability-check" in command:
                return json.dumps(CAPABILITY)

        with tempfile.TemporaryDirectory() as work, patch.object(suite, "ROOT", Path(work)):
            products = Path(work) / ".build/release"
            products.mkdir(parents=True)
            with contextlib.redirect_stdout(io.StringIO()):
                for phase in suite.PHASES.values():
                    phase(record, REVISION)

        def command_for(arg):
            [command] = [c for c in calls if arg in c]
            return command

        self.assertIn("--filter", command_for("--sanitize=address"))
        self.assertIn("AegisCoreTests|AegisPhysicsTests", command_for("--sanitize=address"))
        self.assertIn("--with-metal", command_for("Scripts/test-demo-arguments.py"))
        self.assertIn("--with-metal", command_for("Scripts/test-scene-authoring-cli.py"))
        self.assertIn("--require-metal", command_for("Scripts/run-clean-room-candidate.py"))
        self.assertEqual(command_for("Scripts/run-clean-room-candidate.py")[-2:], ("--engine-revision", REVISION))
        self.assertTrue(command_for("--metalfx-pilot"))
        self.assertEqual(command_for("--hi-z")[-2:], ("--visibility-check", "--hi-z"))
        build = command_for("Scripts/compile-production-metallib.py")
        self.assertEqual(compiled, [build[build.index("--out") + 1]])
        for script in ("run-parser-corpus.py", "test-pinned-scene-packaging.py", "compile-metal-shaders.py",
                       "test-jolt-admission.sh", "test-sector-checkpoint.py", "test-static-gltf-compiler.py"):
            self.assertTrue(command_for("Scripts/" + script))
        for command in calls:
            if command[0] == "swift":
                self.assertIn("--force-resolved-versions", command)
                self.assertEqual(command[command.index("--jobs") + 1], "2")

    def test_clean_runner_does_not_use_inherited_shader_artifacts_or_capture_paths(self):
        inherited = {"AEGIS_TEST_PRODUCTION_METALLIB": "other-build", "AEGIS_CLUSTER_LOD_CAPTURE_DIR": "unrelated"}
        with patch.dict(suite.os.environ, inherited, clear=True), \
                patch.object(suite.sys, "platform", "darwin"), \
                patch.object(suite.sys, "argv", ["verify-macos.py", "--phase", "release"]), \
                patch.object(suite, "clean_revision", return_value=REVISION), \
                patch.object(suite, "verify") as verify, contextlib.redirect_stdout(io.StringIO()):
            suite.main()
            verify.assert_called_once_with("release", REVISION)
            for name in inherited:
                self.assertNotIn(name, suite.os.environ)

    def test_direct_child_faults_stay_distinct_and_redacted(self):
        path = "/private-test-name/command"
        command = (path, "--label", "private-identifier")
        for error, fields in (
            (suite.PhaseFailure("secret", -6, command, path), dict(outcome="signal", signal=6)),
            (suite.PhaseFailure("secret", 134, command, path), dict(outcome="exit", exitStatus=134)),
            (suite.PhaseTimeout("secret", 1, 2, command, path), dict(outcome="timeout")),
            (suite.PhaseOutputLimit("secret", 7), dict(outcome="outputLimit")),
            (suite.PhaseError(path), dict(outcome="phaseFailure")),
        ):
            with patch.object(suite, "clean_revision"), \
                    patch.object(suite, "run_phase", side_effect=[None, error]) as run, \
                    contextlib.redirect_stderr(io.StringIO()) as output:
                with self.assertRaises(suite.PhaseError) as caught:
                    suite.verify("tests", REVISION)
                self.assertIs(caught.exception, error)
                self.assertEqual(run.call_count, 2)
                line = output.getvalue()
                self.assertLessEqual(len(line), 256)
                self.assertTrue(line.startswith("Native phase failure: "))
                self.assertEqual(json.loads(line.split(": ", 1)[1]),
                                 dict(schemaVersion=1, phase="tests", step=2, engineRevision=REVISION, **fields))

    def test_deadline_before_launch_is_distinct_from_a_child_timeout(self):
        with patch.object(suite, "clean_revision"), patch.object(suite, "run_phase") as run, \
                patch.object(suite.time, "monotonic", side_effect=(0, 1, suite.PHASE_SECONDS)), \
                contextlib.redirect_stderr(io.StringIO()) as output:
            with self.assertRaises(suite.PhaseError):
                suite.verify("tests", REVISION)
            self.assertEqual(run.call_count, 1)
            self.assertEqual(json.loads(output.getvalue().split(": ", 1)[1]),
                             dict(schemaVersion=1, phase="tests", step=2, engineRevision=REVISION,
                                  outcome="phaseDeadline"))

    def test_failed_check_stops_the_phase(self):
        with patch.object(suite, "clean_revision"), \
                patch.object(suite, "run_phase", side_effect=suite.PhaseError("fixture")) as run, \
                contextlib.redirect_stderr(io.StringIO()):
            with self.assertRaises(suite.PhaseError):
                suite.verify("release", REVISION)
            self.assertEqual(run.call_count, 1)

    def test_dirty_sources_or_a_moved_head_cannot_pass(self):
        for change in ("M Script", " M Source", "?? Extra.swift"):
            with self.subTest(change=change), patch.object(suite.subprocess, "check_output",
                                                          side_effect=[REVISION, change]), \
                    patch.object(suite, "run_phase") as run:
                with self.assertRaisesRegex(ValueError, "clean checkout"):
                    suite.verify("tests", REVISION)
                run.assert_not_called()
        with patch.object(suite.subprocess, "check_output", side_effect=[REVISION, "", "f" * 40]), \
                patch.object(suite, "run_phase"), contextlib.redirect_stdout(io.StringIO()) as output:
            with self.assertRaisesRegex(ValueError, "revision changed"):
                suite.verify("sanitizer", REVISION)
            self.assertNotIn("PASS", output.getvalue())


if __name__ == "__main__":
    unittest.main()
