#!/usr/bin/env python3
import importlib.util
import json
import runpy
from pathlib import Path
import subprocess
import sys
import unittest
from unittest.mock import patch

path = Path(__file__).with_name("validation-lab.py")
spec = importlib.util.spec_from_file_location("validation_lab", path)
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)


class LabTests(unittest.TestCase):
    def test_checkout_pin_requires_one_complete_commit_and_no_retry(self):
        sha = b"a" * 40
        with patch.object(lab, "capture", return_value=sha + b"\n") as capture:
            self.assertEqual(lab.checkout_revision(), sha.decode())
            capture.assert_called_once_with([lab.checkout_git(), "--git-dir=.git", "rev-parse",
                                             "--verify", "HEAD^{commit}"], 5, checkout=True)
        for invalid in (sha, sha + b"\n\n", b"g" * 40 + b"\n", b" " + sha + b"\n"):
            with patch.object(lab, "capture", return_value=invalid), self.assertRaises(ValueError):
                lab.checkout_revision()
        with patch.object(lab, "capture", side_effect=lab.CaptureTimeout("output")) as capture:
            with self.assertRaises(lab.CaptureTimeout):
                lab.checkout_revision()
            capture.assert_called_once()

    def test_checkout_uses_only_system_git(self):
        with patch.object(lab.sys, "platform", "darwin"), patch.object(Path, "lstat") as lookup:
            lookup.side_effect = FileNotFoundError()
            self.assertEqual(lab.checkout_git(), "/usr/bin/git")
            lookup.side_effect = None
            lookup.return_value.st_uid = 0
            lookup.return_value.st_mode = 0o100755
            self.assertEqual(lab.checkout_git(), "/Library/Developer/CommandLineTools/usr/bin/git")
            for mode in (0o100775, 0o120755, 0o100644):
                lookup.return_value.st_mode = mode
                self.assertEqual(lab.checkout_git(), "/usr/bin/git")
            lookup.return_value.st_mode = 0o100755
            lookup.return_value.st_uid = 501
            self.assertEqual(lab.checkout_git(), "/usr/bin/git")

    def test_workload_gate_requires_exact_scope(self):
        gate = lab.consumer_gate("temporal")
        self.assertTrue(lab.matches_gate("temporal", gate))
        self.assertFalse(lab.matches_gate("recovery", gate))
        self.assertFalse(lab.matches_gate("temporal", dict(gate, version="2")))
        self.assertFalse(lab.matches_gate("temporal", dict(gate, kind="offline_tool")))

    def test_only_join_matching_consumer_workloads(self):
        revision = "1" * 40
        row = dict(consumer="missing")
        record = dict(workload=lab.consumer_gate("weather"), engineRevision="2" * 40,
                      consumer=dict(revision="3" * 40), evidence=[])
        lab.attach_consumer(row, "materials", revision, record)
        self.assertEqual(row, {"consumer": "missing"})
        with self.assertRaisesRegex(ValueError, "mixed revisions"):
            lab.attach_consumer(row, "weather", revision, record)
        self.assertEqual(row, {"consumer": "missing"})
        record["engineRevision"] = revision
        lab.attach_consumer(row, "weather", revision, record)
        self.assertEqual(row["consumer"], "pass")
        self.assertEqual(row["consumerPin"], record["consumer"])

    def test_matrix_separates_lab_and_consumer(self):
        revision = "a" * 40
        item = lab.CATALOG["temporal"]
        record = dict(id="temporal", command=item["command"], repeatExact=True,
                      workloadSHA256=lab.digest(lab.encode(item)), status="passed",
                      resultSHA256=lab.digest(b"{}"), result={}, binarySHA256="b" * 64)
        receipt = dict(schemaVersion=1, checkoutRevision=revision, evidenceScope="synthetic",
                       catalogSHA256=lab.digest(lab.encode(lab.CATALOG)),
                       device=dict(os="test", chip="test", architecture="arm64"),
                       scenarios=[record, dict(id="weather", status="unsupported")])
        rows = {r["id"]: r for r in lab.matrix(lab.encode(receipt), revision)["rows"]}
        self.assertEqual(rows["temporal"]["lab"], "diagnostic-only")
        self.assertEqual(rows["temporal"]["consumer"], "missing")
        self.assertEqual(rows["weather"]["lab"], "unsupported")
        self.assertEqual(rows["recovery"]["lab"], "missing")
        for invalid in (dict(receipt, checkoutRevision="c" * 40),
                        dict(receipt, scenarios=[record, record]),
                        dict(receipt, scenarios=[dict(record, result={"changed": True})])):
            with self.assertRaises(ValueError):
                lab.matrix(lab.encode(invalid), revision)

    def test_discovery_and_inspection(self):
        catalog = json.loads(subprocess.check_output([sys.executable, path, "list"]))
        validator = runpy.run_path(str(lab.ROOT / "Scripts/validate-capabilities.py"))
        registry, error = validator["load_registry"]()
        self.assertIsNone(error)
        ids = {i["id"] for i in registry["capabilities"]}
        self.assertEqual(len(catalog["scenarios"]), len(lab.CATALOG))
        for scenario in catalog["scenarios"]:
            self.assertIn(scenario["capability"], ids)
            self.assertGreater(scenario["issue"], 0)
        pair = json.loads(subprocess.check_output([sys.executable, path, "inspect", "recovery", "rig"]))
        self.assertEqual([x["id"] for x in pair["scenarios"]], ["recovery", "rig"])

    def test_requests_are_only_selections(self):
        request = dict(schemaVersion=1, scenarios=["recovery"])
        self.assertEqual(lab.manifest(lab.encode(request)), ["recovery"])
        for data in (b"{", b" " * 4097, b'{"schemaVersion":1,"schemaVersion":1,"scenarios":["rig"]}',
                     lab.encode(dict(request, command="ignored")), lab.encode(dict(request, schemaVersion=True))):
            with self.assertRaises(ValueError):
                lab.manifest(data)
        for ids in ([], ["rig", "rig"], ["../rig"], [None], [["rig"]]):
            with self.assertRaises(ValueError):
                lab.select(ids)

    def test_workload_failure_deadline_and_bounds(self):
        for code, error in (("raise SystemExit(2)", ValueError), ("print('x'*65536)", ValueError),
                            ("import time; time.sleep(5)", TimeoutError)):
            with self.assertRaises(error):
                lab.capture([sys.executable, "-c", code], timeout=0.5)

    def test_missed_pipe_notification_does_not_reject_completed_command(self):
        import time

        def quiet(wait):
            time.sleep(min(0.02, wait))
            return []

        with patch.object(lab.selectors.DefaultSelector, "select", side_effect=quiet):
            self.assertEqual(lab.capture([sys.executable, "-c", "print('revision')"], timeout=2),
                             b"revision\n")

    def test_capture_deadline_includes_launch_output_and_final_poll(self):
        # Five seconds total. EOF at four leaves only one second for exit.
        for launch, output, exit_time, phase in [(6, 6, 6, "launch"), (1, 6, 6, "output"),
                                                  (1, 4, 6, "exit"), (1, 4, 4.9, None)]:
            with self.subTest(phase=phase), patch.object(lab, "time") as clock, \
                 patch.object(lab, "subprocess") as commands, patch.object(lab, "os") as system, \
                 patch.object(lab.selectors, "DefaultSelector"):
                clock.monotonic.return_value = 0

                def start(*args, **kwargs):
                    clock.monotonic.return_value = launch
                    return commands.child

                def read(*args):
                    clock.monotonic.return_value = output
                    return next(chunks)

                def poll():
                    clock.monotonic.return_value = exit_time
                    return 0

                chunks = iter([b"ok", b""])
                commands.Popen.side_effect = start
                commands.child.__enter__.return_value.poll.side_effect = poll
                system.read.side_effect = read
                if phase:
                    with self.assertRaises(TimeoutError) as raised:
                        lab.capture(["fixture"], timeout=5)
                    self.assertEqual(raised.exception.phase, phase)
                else:
                    self.assertEqual(lab.capture(["fixture"], timeout=5), b"ok")

    def test_output_timeout_distinguishes_child_and_pipe_progress(self):
        for status in (None, 0, 1):
            for partial in (False, True):
                with self.subTest(status=status, partial=partial), patch.object(lab, "time") as clock, \
                     patch.object(lab, "subprocess") as commands, patch.object(lab, "os") as system, \
                     patch.object(lab.selectors, "DefaultSelector") as selector:
                    child = commands.Popen.return_value.__enter__.return_value
                    child.poll.return_value = status
                    clock.monotonic.return_value = 0
                    system.read.side_effect = ([b"private"] if partial else []) + [BlockingIOError()]
                    selector.return_value.__enter__.return_value.select.side_effect = (
                        lambda _: setattr(clock.monotonic, "return_value", 5))
                    with self.assertRaises(lab.CaptureTimeout) as caught:
                        lab.capture(["fixture"], timeout=5)
                    self.assertEqual(caught.exception.phase, "output")
                    self.assertIs(caught.exception.child_exited, status is not None)
                    self.assertIs(caught.exception.received_output, partial)
                    self.assertEqual(child.kill.called, status is None)
                    self.assertEqual(child.wait.called, status is None)

    def test_output_cannot_hide_a_failed_exit(self):
        with self.assertRaises(ValueError):
            lab.capture([sys.executable, "-c", "print('ok'); raise SystemExit(2)"])

    def test_interruption_reaps_the_active_process(self):
        spawned = []
        popen = subprocess.Popen

        def track(*args, **kwargs):
            spawned.append(popen(*args, **kwargs))
            return spawned[-1]

        with patch.object(lab.subprocess, "Popen", side_effect=track), \
             patch.object(lab.selectors.DefaultSelector, "select", side_effect=KeyboardInterrupt):
            with self.assertRaises(KeyboardInterrupt):
                lab.capture([sys.executable, "-c", "import time; time.sleep(10)"])
        self.assertIsNotNone(spawned[0].returncode)

    def test_skip_and_failure_never_pass(self):
        with patch.object(lab, "capture") as capture:
            self.assertEqual(lab.run("navigation")["status"], "unavailable")
            self.assertEqual(lab.run("vehicles")["status"], "blocked")
            capture.assert_not_called()
        with patch.object(lab, "BIN", path.parent), patch.dict(lab.CATALOG, {
                "recovery": dict(lab.CATALOG["recovery"], command=[path.name, "--fixture"])}):
            with patch.object(lab, "capture", return_value=b"[]"):
                self.assertEqual(lab.run("recovery")["status"], "failed")
            with patch.object(lab, "capture", side_effect=lab.CaptureTimeout("output")):
                record = lab.run("recovery")
                self.assertEqual((record["status"], record["timeoutPhase"]), ("timed_out", "output"))

    def test_compare_requires_equivalent_inputs(self):
        result = {"a": 1}
        row = dict(id="temporal", status="passed", result=result, binarySHA256="a"*64,
                   workloadSHA256="b"*64, resultSHA256=lab.digest(lab.encode(result)))
        baseline = dict(schemaVersion=1, catalogSHA256="c"*64, device={}, evidenceScope="synthetic",
                        status="passed", scenarios=[row])
        candidate = dict(baseline, scenarios=[dict(row, resultSHA256="d"*64)])
        lab.compare(baseline, candidate)
        self.assertEqual(candidate["status"], "different")
        with self.assertRaises(ValueError):
            lab.compare(dict(baseline, device={"chip": "other"}), baseline)


if __name__ == "__main__":
    unittest.main()
