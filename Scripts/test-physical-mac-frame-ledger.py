#!/usr/bin/env python3
"""Exercise the command-line frame-ledger producer with synthetic offline events."""

from __future__ import annotations

import csv
import hashlib
import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock


ROOT = Path(__file__).resolve().parents[1]
TOOL = ROOT / "Scripts/produce-physical-mac-frame-ledger.py"
FIXTURE = ROOT / "Tests/Fixtures/PhysicalMacFrameLedger/synthetic-events.jsonl"
ADAPTIVE_FIXTURE = ROOT / "Tests/Fixtures/PhysicalMacFrameLedger/synthetic-adaptive-events.jsonl"
REPORT_TOOL = ROOT / "Scripts/report-physical-mac-captures.py"
SPEC = importlib.util.spec_from_file_location("frame_ledger_producer", TOOL)
assert SPEC is not None and SPEC.loader is not None
producer = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(producer)
REPORT_SPEC = importlib.util.spec_from_file_location("physical_mac_report", REPORT_TOOL)
assert REPORT_SPEC is not None and REPORT_SPEC.loader is not None
reporter = importlib.util.module_from_spec(REPORT_SPEC)
REPORT_SPEC.loader.exec_module(reporter)


def _read_fixture() -> list[dict[str, object]]:
    return [json.loads(line) for line in FIXTURE.read_text(encoding="utf-8").splitlines()]


def _read_adaptive_fixture() -> list[dict[str, object]]:
    return [json.loads(line) for line in ADAPTIVE_FIXTURE.read_text(encoding="utf-8").splitlines()]


def _write_events(path: Path, events: list[dict[str, object]]) -> None:
    with path.open("w", encoding="utf-8", newline="") as handle:
        for event in events:
            handle.write(json.dumps(event, sort_keys=True, separators=(",", ":")) + "\n")


class PhysicalMacFrameLedgerTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temporary = tempfile.TemporaryDirectory(prefix="aegis-frame-ledger-")
        self.root = Path(self.temporary.name)

    def tearDown(self) -> None:
        self.temporary.cleanup()

    def _run(self, events: list[dict[str, object]], name: str = "run") -> subprocess.CompletedProcess[str]:
        input_path = self.root / f"{name}.jsonl"
        output_path = self.root / name
        _write_events(input_path, events)
        return subprocess.run([sys.executable, str(TOOL), str(input_path), str(output_path)],
                              capture_output=True, text=True, check=False)

    def test_cli_joins_disordered_callbacks_and_keeps_the_report_csv_contract(self) -> None:
        result = self._run(_read_fixture())
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("performance targets remain unverified", result.stdout)
        output = self.root / "run"
        evidence = json.loads((output / "producer-evidence.json").read_text(encoding="utf-8"))
        self.assertTrue(evidence["captureEvidenceComplete"])
        self.assertEqual(evidence["schemaVersion"], 1)
        self.assertEqual(evidence["performanceTargets"], "unverified")
        self.assertEqual(evidence["source"]["buildId"], "synthetic-frame-ledger-v1")
        self.assertEqual(evidence["routeSha256"], "d" * 64)
        self.assertEqual(evidence["hardwareReportSha256"], "c" * 64)
        self.assertEqual(evidence["workloadSha256"], "e" * 64)
        self.assertEqual(evidence["protocol"], {"measuredSeconds": 180, "warmupSeconds": 60})
        self.assertEqual(evidence["counts"]["callbackReceiptOrderDisorderCount"], 1)
        self.assertEqual(evidence["counts"]["repeatedFramePresentations"], 1)

        with (output / "rendered-frames.csv").open(encoding="utf-8", newline="") as handle:
            frame_rows = list(csv.DictReader(handle))
        with (output / "presentations.csv").open(encoding="utf-8", newline="") as handle:
            presentation_rows = list(csv.DictReader(handle))
        self.assertEqual(list(frame_rows[0]), reporter.CSV_HEADERS["rendered-frames.csv"])
        self.assertEqual(list(presentation_rows[0]), reporter.CSV_HEADERS["presentations.csv"])
        self.assertEqual([row["frame_id"] for row in frame_rows], ["1", "2", "3"])
        self.assertEqual([row["frame_id"] for row in presentation_rows], ["1", "2", "3", "3"])
        times = [float(row["presented_at_seconds"]) for row in presentation_rows]
        self.assertEqual(times, sorted(times))

        with (output / "route-frame-identities.csv").open(encoding="utf-8", newline="") as handle:
            identities = list(csv.DictReader(handle))
        self.assertEqual(len(identities), len(frame_rows) + len(presentation_rows))
        repeated = [row for row in identities if row["record_type"] == "presentation" and row["record_id"] == "4"]
        self.assertEqual(repeated[0]["frame_id"], "3")
        self.assertEqual(repeated[0]["route_frame_id_sha256"], hashlib.sha256(b"route-tick-0003").hexdigest())

    def test_mixed_tier_contract_reports_per_tier_and_keeps_output_fixed(self) -> None:
        result = self._run(_read_adaptive_fixture(), "adaptive")
        self.assertEqual(result.returncode, 0, result.stderr)
        evidence = json.loads((self.root / "adaptive/producer-evidence.json").read_text(encoding="utf-8"))
        self.assertEqual(evidence["schemaVersion"], 2)
        self.assertEqual(evidence["capturePolicy"]["contractVersion"], 1)
        self.assertTrue(evidence["captureEvidenceComplete"])
        self.assertEqual(evidence["tierUsage"]["quality_2560x1440"]["renderedFrames"], 2)
        self.assertEqual(evidence["tierUsage"]["balanced_1920x1080"]["renderedFrames"], 1)
        self.assertEqual(evidence["tierUsage"]["balanced_1920x1080"]["transitionsIntoTier"], 1)
        self.assertEqual(evidence["counts"]["visualSamples"], 2)
        self.assertEqual(evidence["counts"]["callbacksReceived"], 4)
        self.assertEqual(evidence["counts"]["repeatedFramePresentations"], 1)
        self.assertEqual(evidence["tierUsage"]["balanced_1920x1080"]["distinctPresentedFrames"], 1)
        with (self.root / "adaptive/rendered-frames.csv").open(encoding="utf-8", newline="") as handle:
            frames = list(csv.DictReader(handle))
        self.assertEqual(list(frames[0]), producer.ADAPTIVE_CSV_HEADERS["rendered-frames.csv"])
        self.assertEqual([row["internal_tier_id"] for row in frames], [
            "quality_2560x1440", "quality_2560x1440", "balanced_1920x1080",
        ])
        self.assertEqual({(row["output_width"], row["output_height"]) for row in frames}, {("3840", "2160")})
        with (self.root / "adaptive/presentations.csv").open(encoding="utf-8", newline="") as handle:
            presentations = list(csv.DictReader(handle))
        self.assertEqual([row["frame_id"] for row in presentations], ["1", "2", "3", "3"])
        with (self.root / "adaptive/visual-samples.csv").open(encoding="utf-8", newline="") as handle:
            samples = list(csv.DictReader(handle))
        self.assertEqual([row["internal_tier_id"] for row in samples], [
            "quality_2560x1440", "balanced_1920x1080",
        ])

    def test_adaptive_events_join_when_gpu_present_and_pixel_events_arrive_out_of_order(self) -> None:
        events = _read_adaptive_fixture()
        header, renders = events[0], [event for event in events if event.get("type") == "render"]
        repeats = [event for event in events if event.get("type") == "repeat"]
        callbacks = [event for event in events if event.get("type") == "presented"]
        samples = [event for event in events if event.get("type") == "visualSample"]
        summary = events[-1]
        reordered = [header, *samples, *callbacks, *repeats, *reversed(renders), summary]
        result = self._run(reordered, "adaptive-reordered")
        self.assertEqual(result.returncode, 0, result.stderr)
        evidence = json.loads((self.root / "adaptive-reordered/producer-evidence.json").read_text(encoding="utf-8"))
        self.assertTrue(evidence["captureEvidenceComplete"])
        self.assertEqual(evidence["counts"]["callbacksReceived"], 4)
        self.assertEqual(evidence["counts"]["visualSamples"], 2)

    def test_adaptive_visual_samples_fail_closed_for_bad_identity_duplicate_and_drain(self) -> None:
        cases = ("wrong-capture", "wrong-frame", "wrong-extent", "duplicate", "late", "dropped", "missing")
        for case in cases:
            with self.subTest(case=case):
                events = _read_adaptive_fixture()
                samples = [event for event in events if event.get("type") == "visualSample"]
                summary = events[-1]
                if case == "wrong-capture":
                    samples[0]["captureId"] = "00000000-0000-4000-8000-000000000094"
                    diagnostic = "visual_sample_frame_or_extent_mismatch"
                elif case == "wrong-frame":
                    samples[0]["frameId"] = 99
                    diagnostic = "visual_sample_frame_or_extent_mismatch"
                elif case == "wrong-extent":
                    samples[0]["outputWidth"] = 4000
                    diagnostic = "visual_sample_frame_or_extent_mismatch"
                elif case == "duplicate":
                    duplicate = dict(samples[0])
                    duplicate["sampleId"] = "visual-duplicate"
                    events[events.index(samples[1])] = duplicate
                    diagnostic = "duplicate_visual_samples_for_frame"
                elif case == "late":
                    samples[1]["sampledAtSeconds"] = 245.01
                    diagnostic = "visual_sample_exceeds_bounded_drain"
                elif case == "dropped":
                    events.remove(samples[1])
                    summary["visualSamplesRecorded"] = 1
                    summary["excludedSubmissions"] = 1
                    diagnostic = "terminal_summary_excludedsubmissions_nonzero"
                else:
                    events.remove(samples[1])
                    diagnostic = "terminal_summary_visualsamplesrecorded_mismatch"

                result = self._run(events, f"adaptive-{case}")
                self.assertEqual(result.returncode, 2, result.stderr)
                evidence_path = self.root / f"adaptive-{case}/producer-evidence.json"
                evidence = json.loads(evidence_path.read_text(encoding="utf-8"))
                self.assertFalse(evidence["captureEvidenceComplete"])
                codes = {item["code"] for item in evidence["diagnostics"]}
                self.assertIn(diagnostic, codes)

    def test_adaptive_initial_tier_dwell_is_enforced_from_first_frame(self) -> None:
        events = _read_adaptive_fixture()
        renders = [event for event in events if event.get("type") == "render"]
        renders[1]["elapsedSeconds"] = 61.0
        renders[2]["elapsedSeconds"] = 64.999
        result = self._run(events, "adaptive-dwell-short")
        self.assertEqual(result.returncode, 2)
        self.assertIn("minimum five-second dwell", result.stderr)
        self.assertFalse((self.root / "adaptive-dwell-short").exists())

    def test_adaptive_dwell_accepts_exact_five_second_boundary_before_later_coverage_gap(self) -> None:
        events = _read_adaptive_fixture()
        renders = [event for event in events if event.get("type") == "render"]
        renders[1]["elapsedSeconds"] = 61.0
        renders[2]["elapsedSeconds"] = 65.0
        result = self._run(events, "adaptive-dwell-boundary")
        self.assertEqual(result.returncode, 2)
        self.assertNotIn("minimum five-second dwell", result.stderr)

    def test_adaptive_invalid_transition_reason_shapes_fail_without_tracebacks(self) -> None:
        for name, invalid_reason in (("array", []), ("object", {})):
            with self.subTest(shape=name):
                events = _read_adaptive_fixture()
                first_render = next(event for event in events if event.get("type") == "render")
                first_render["transitionReason"] = invalid_reason
                result = self._run(events, f"adaptive-transition-{name}")
                self.assertEqual(result.returncode, 2)
                self.assertIn("transitionReason is unsupported", result.stderr)
                self.assertNotIn("Traceback", result.stderr)

    def test_mixed_tier_contract_rejects_undeclared_size_and_changed_output(self) -> None:
        cases = (
            ("undeclared-tier", {"internalTierId": "undeclared_2048x1152", "internalWidth": 2048,
                                  "internalHeight": 1152}, "undeclared internal tier"),
            ("changed-output", {"outputWidth": 4000}, "changed the fixed 3840x2160 output extent"),
        )
        for name, updates, message in cases:
            with self.subTest(case=name):
                events = _read_adaptive_fixture()
                render = next(event for event in events if event.get("type") == "render")
                render.update(updates)
                result = self._run(events, name)
                self.assertEqual(result.returncode, 2)
                self.assertIn(message, result.stderr)
                self.assertFalse((self.root / name).exists())

    def test_missing_callback_writes_diagnostic_ledgers_and_fails(self) -> None:
        events = _read_fixture()
        events = [event for event in events if event.get("callbackId") != "callback-0002"]
        for index, event in enumerate((item for item in events if item.get("type") == "presented"), start=1):
            event["observedIndex"] = index
        result = self._run(events, "missing")
        self.assertEqual(result.returncode, 2)
        evidence = json.loads((self.root / "missing/producer-evidence.json").read_text(encoding="utf-8"))
        self.assertFalse(evidence["captureEvidenceComplete"])
        self.assertEqual(evidence["counts"]["callbacksMissing"], 1)
        self.assertIn({"code": "missing_callbacks", "count": 1}, evidence["diagnostics"])

    def test_terminal_summary_detects_a_lost_repeat_and_its_callback(self) -> None:
        events = [event for event in _read_fixture()
                  if event.get("presentationToken") != "present-0004"]
        result = self._run(events, "lost-pair")
        self.assertEqual(result.returncode, 2)
        evidence = json.loads((self.root / "lost-pair/producer-evidence.json").read_text(encoding="utf-8"))
        self.assertFalse(evidence["captureEvidenceComplete"])
        self.assertEqual(evidence["counts"]["callbacksMissing"], 0)
        diagnostic_codes = {item["code"] for item in evidence["diagnostics"]}
        self.assertIn("terminal_summary_acceptedsubmissions_mismatch", diagnostic_codes)
        self.assertIn("terminal_summary_callbacksreceived_mismatch", diagnostic_codes)

    def test_missing_terminal_summary_is_rejected_before_output(self) -> None:
        events = [event for event in _read_fixture() if event.get("type") != "summary"]
        result = self._run(events, "missing-summary")
        self.assertEqual(result.returncode, 2)
        self.assertIn("one terminal recorder summary", result.stderr)
        self.assertFalse((self.root / "missing-summary").exists())

    def test_nonzero_exclusions_or_segment_breaks_fail_completeness(self) -> None:
        events = _read_fixture()
        summary = next(event for event in events if event.get("type") == "summary")
        summary["excludedSubmissions"] = 1
        summary["segmentBreaks"] = 1
        result = self._run(events, "excluded")
        self.assertEqual(result.returncode, 2)
        evidence = json.loads((self.root / "excluded/producer-evidence.json").read_text(encoding="utf-8"))
        codes = {item["code"] for item in evidence["diagnostics"]}
        self.assertIn("terminal_summary_excludedsubmissions_nonzero", codes)
        self.assertIn("terminal_summary_segmentbreaks_nonzero", codes)

    def test_output_order_with_backwards_frame_identity_fails_report_contract(self) -> None:
        events = _read_fixture()
        repeated = next(event for event in events if event.get("type") == "repeat")
        repeated["frameId"] = 1
        repeated["routeFrameId"] = "route-tick-0001"
        repeated["elapsedSeconds"] = 199.0
        callback = next(event for event in events if event.get("callbackId") == "callback-0004")
        callback["presentedAtSeconds"] = 200.0
        result = self._run(events, "backwards-frame")
        self.assertEqual(result.returncode, 2)
        evidence = json.loads((self.root / "backwards-frame/producer-evidence.json").read_text(encoding="utf-8"))
        self.assertIn({"code": "presented_frame_ids_move_backwards", "count": 1}, evidence["diagnostics"])
        with (self.root / "backwards-frame/presentations.csv").open(encoding="utf-8", newline="") as handle:
            rows = list(csv.DictReader(handle))
        self.assertEqual([row["frame_id"] for row in rows], ["1", "2", "1", "3"])

    def test_repeated_presentation_requires_matching_actual_drawable_dimensions(self) -> None:
        events = _read_fixture()
        repeated = next(event for event in events if event.get("type") == "repeat")
        repeated["drawableWidth"] = 3840
        repeated["drawableHeight"] = 2160
        result = self._run(events, "resize-mismatch")
        self.assertEqual(result.returncode, 2)
        evidence = json.loads((self.root / "resize-mismatch/producer-evidence.json").read_text(encoding="utf-8"))
        self.assertIn({"code": "presentation_drawable_dimensions_missing_or_mismatched", "count": 1},
                      evidence["diagnostics"])

    def test_duplicate_callback_is_not_confused_with_repeated_frame_content(self) -> None:
        events = _read_fixture()
        duplicate = dict(next(event for event in events if event.get("callbackId") == "callback-0001"))
        duplicate["callbackId"] = "callback-duplicate"
        duplicate["observedIndex"] = 5
        events.insert(len(events) - 1, duplicate)
        result = self._run(events, "duplicate")
        self.assertEqual(result.returncode, 2)
        evidence = json.loads((self.root / "duplicate/producer-evidence.json").read_text(encoding="utf-8"))
        self.assertFalse(evidence["captureEvidenceComplete"])
        self.assertIn({"code": "duplicate_callbacks_for_presentation_token", "count": 1}, evidence["diagnostics"])
        self.assertEqual(evidence["counts"]["repeatedFramePresentations"], 1)

    def test_unavailable_gpu_timing_is_explicit_and_fails_capture_completeness(self) -> None:
        events = _read_fixture()
        frame = next(event for event in events if event.get("type") == "render" and event.get("frameId") == 2)
        frame["gpuStartSeconds"] = None
        frame["gpuEndSeconds"] = None
        result = self._run(events, "missing-gpu")
        self.assertEqual(result.returncode, 2)
        evidence = json.loads((self.root / "missing-gpu/producer-evidence.json").read_text(encoding="utf-8"))
        self.assertIn({"code": "gpu_timing_missing", "count": 1}, evidence["diagnostics"])
        with (self.root / "missing-gpu/rendered-frames.csv").open(encoding="utf-8", newline="") as handle:
            rows = list(csv.DictReader(handle))
        self.assertEqual(rows[1]["gpu_ms"], "")

    def test_physical_profile_must_match_the_declared_hardware_target(self) -> None:
        events = _read_fixture()
        events[0]["evidenceScope"] = "physical"
        events[0]["hostProfile"] = "m1_max_32gb"
        result = self._run(events, "wrong-physical-target")
        self.assertEqual(result.returncode, 2)
        self.assertIn("native 4K/60", result.stderr)
        self.assertFalse((self.root / "wrong-physical-target").exists())

    def test_current_device_accepts_only_bounded_physical_native_v1_targets(self) -> None:
        base = _read_fixture()[0]
        base["evidenceScope"] = "physical"
        base["hostProfile"] = "current_device"
        for width, height, fps in ((1, 1, 30), (1920, 1080, 60), (3840, 2160, 120)):
            with self.subTest(width=width, height=height, fps=fps):
                header = json.loads(json.dumps(base))
                header["target"] = {"targetFPS": fps, "outputMode": "native", "internalWidth": width,
                                    "internalHeight": height, "outputWidth": width, "outputHeight": height}
                self.assertEqual(producer._validate_header(header)["target"], header["target"])
        header = json.loads(json.dumps(base))
        header["target"] = {"targetFPS": 60, "outputMode": "native", "internalWidth": 1920,
                            "internalHeight": 1080, "outputWidth": 1920, "outputHeight": 1080}
        for key, value in (("targetFPS", 59), ("outputMode", "reconstructed"), ("internalWidth", 1919),
                           ("outputWidth", 3841), ("outputHeight", 2161), ("internalHeight", 0)):
            with self.subTest(key=key, value=value):
                invalid = json.loads(json.dumps(header))
                invalid["target"][key] = value
                with self.assertRaises(producer.ProducerError):
                    producer._validate_header(invalid)
        header["evidenceScope"] = "synthetic"
        with self.assertRaises(producer.ProducerError):
            producer._validate_header(header)
        adaptive = _read_adaptive_fixture()[0]
        adaptive["evidenceScope"] = "physical"
        adaptive["hostProfile"] = "current_device"
        with self.assertRaises(producer.ProducerError):
            producer._validate_header(adaptive)

    def test_reconstructed_target_requires_both_internal_dimensions_to_be_smaller(self) -> None:
        for index, dimensions in enumerate(((3840, 1080), (1920, 2160)), start=1):
            with self.subTest(dimensions=dimensions):
                events = _read_fixture()
                header = events[0]
                header["evidenceScope"] = "physical"
                header["hostProfile"] = "base_m1_8gb"
                header["target"].update({
                    "targetFPS": 30, "outputMode": "reconstructed",
                    "internalWidth": dimensions[0], "internalHeight": dimensions[1],
                    "outputWidth": 3840, "outputHeight": 2160,
                })
                result = self._run(events, f"base-boundary-{index}")
                self.assertEqual(result.returncode, 2)
                self.assertIn("smaller internal pixels", result.stderr)
                self.assertFalse((self.root / f"base-boundary-{index}").exists())

    def test_existing_output_is_never_overwritten(self) -> None:
        events = _read_fixture()
        first = self._run(events, "once")
        self.assertEqual(first.returncode, 0, first.stderr)
        before = (self.root / "once/presentations.csv").read_bytes()
        input_path = self.root / "again.jsonl"
        _write_events(input_path, events)
        second = subprocess.run([sys.executable, str(TOOL), str(input_path), str(self.root / "once")],
                                capture_output=True, text=True, check=False)
        self.assertEqual(second.returncode, 2)
        self.assertIn("refusing to overwrite", second.stderr)
        self.assertEqual((self.root / "once/presentations.csv").read_bytes(), before)

    def test_malformed_unicode_and_overflow_return_controlled_errors(self) -> None:
        events = _read_fixture()
        next(event for event in events if event.get("type") == "render")["routeFrameId"] = chr(0xD800)
        malformed = self._run(events, "bad-unicode")
        self.assertEqual(malformed.returncode, 2)
        self.assertNotIn("Traceback", malformed.stderr)
        self.assertFalse((self.root / "bad-unicode").exists())

        events = _read_fixture()
        next(event for event in events if event.get("type") == "render")["cpuEndSeconds"] = 1e308
        overflow = self._run(events, "overflow-duration")
        self.assertEqual(overflow.returncode, 2)
        self.assertNotIn("Traceback", overflow.stderr)
        self.assertFalse((self.root / "overflow-duration").exists())

    def test_write_failure_does_not_leave_partial_output(self) -> None:
        events = _read_fixture()
        input_path = self.root / "write-failure.jsonl"
        output_path = self.root / "write-failure"
        _write_events(input_path, events)
        original_write = producer._write_new
        calls = 0

        def fail_after_first(path: Path, content: bytes) -> None:
            nonlocal calls
            calls += 1
            if calls == 1:
                original_write(path, content)
            else:
                raise OSError("synthetic write failure")

        with mock.patch.object(producer, "_write_new", side_effect=fail_after_first):
            with self.assertRaisesRegex(OSError, "synthetic write failure"):
                producer.produce(input_path, output_path)
        self.assertFalse(output_path.exists())
        self.assertEqual(list(self.root.glob(".write-failure.staging-*")), [])


if __name__ == "__main__":
    unittest.main()
