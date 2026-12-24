#!/usr/bin/env python3
"""Check the bounded parser corpus runner's result accounting."""
from __future__ import annotations

import importlib.util
import unittest
from unittest.mock import patch
from pathlib import Path

RUNNER = Path(__file__).with_name("run-parser-corpus.py")
SPEC = importlib.util.spec_from_file_location("parser_corpus_runner", RUNNER)
assert SPEC is not None and SPEC.loader is not None
RUNNER_MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(RUNNER_MODULE)


class ParserCorpusRunnerTests(unittest.TestCase):
    def test_interruption_reaps_the_separate_swift_session(self):
        for error in (SystemExit(143), KeyboardInterrupt()):
            with self.subTest(error=error), patch.object(RUNNER_MODULE.subprocess, "Popen") as start, \
                    patch.object(RUNNER_MODULE, "stop_process") as stop:
                start.return_value.wait.side_effect = error
                with self.assertRaises(type(error)):
                    RUNNER_MODULE.run_suite(RUNNER_MODULE.SUITES[0], RUNNER_MODULE.time.monotonic() + 1)
                stop.assert_called_once_with(start.return_value)

    def test_summary_uses_the_final_xctest_total(self) -> None:
        output = "Suite Executed 3 tests, with 0 failures\nSelected tests Executed 8 tests, with 1 failure"
        self.assertEqual(RUNNER_MODULE.parse_test_summary(output), (8, 1))

    def test_skipped_or_incomplete_aggregate_cannot_inherit_child_success(self):
        for suffix in ("Executed 3 tests, with 1 test skipped and 0 failures", "Executed 3 tests,"):
            report = "Executed 2 tests, with 0 failures\n" + suffix
            self.assertEqual(RUNNER_MODULE.parse_test_summary(report), (None, None))

    def test_multiple_bundles_keep_only_selected_totals(self):
        header = "Test Suite 'Selected tests' passed at 12:00.\n  "
        output = "Executed 3 tests, with 0 failures\n" + header + "Executed 3 tests, with 0 failures\n"
        self.assertEqual(RUNNER_MODULE.parse_test_summary(output + header + "Executed 0 tests, with 0 failures"), (3, 0))
        self.assertEqual(RUNNER_MODULE.parse_test_summary(output + header + "Executed 1 test, with 1 failure"), (4, 1))
        self.assertEqual(RUNNER_MODULE.parse_test_summary(output + header + "Executed 2 tests, with 1 skipped"), (None, None))

    def test_missing_or_zero_test_summary_fails_closed(self) -> None:
        self.assertEqual(RUNNER_MODULE.parse_test_summary("Build complete!"), (None, None))
        self.assertEqual(RUNNER_MODULE.classify_suite_result(0, 0, 0, False), "failed")
        self.assertEqual(RUNNER_MODULE.classify_suite_result(0, None, None, False), "failed")

    def test_timeouts_and_assertion_failures_are_reported_as_failures(self) -> None:
        self.assertEqual(RUNNER_MODULE.classify_suite_result(None, None, None, True), "timed_out")
        self.assertEqual(RUNNER_MODULE.classify_suite_result(1, 8, 1, False), "failed")
        self.assertEqual(RUNNER_MODULE.classify_suite_result(0, 8, 0, False), "passed")

    def test_report_has_format_and_test_totals_and_explicit_skips(self) -> None:
        results = [
            {
                "format": "SceneDocument JSON",
                "parserEdition": "schema v1",
                "testSuite": "SceneDocumentTests",
                "status": "passed",
                "testsRun": 7,
                "testsFailed": 0,
            },
            {
                "format": "StaticMeshPack JSON",
                "parserEdition": "v1-v5",
                "testSuite": "StaticMeshPackTests",
                "status": "failed",
                "testsRun": 9,
                "testsFailed": 1,
            },
        ]
        report = RUNNER_MODULE.build_report(results, 1.25)
        self.assertEqual(report["summary"]["formatsPassed"], 1)
        self.assertEqual(report["summary"]["formatsFailed"], 1)
        self.assertEqual(report["summary"]["formatsNotRun"], 0)
        self.assertEqual(report["summary"]["testsPassed"], 15)
        self.assertEqual(report["summary"]["testsFailed"], 1)
        self.assertGreaterEqual(report["summary"]["skippedEntries"], 1)

    def test_unstarted_suite_is_distinct_from_a_run_suite(self) -> None:
        results = [
            {"status": "passed", "testsRun": 1, "testsFailed": 0},
            {"status": "not_run", "testsRun": None, "testsFailed": None},
        ]
        report = RUNNER_MODULE.build_report(results, 301)
        self.assertEqual(report["summary"]["formatsRun"], 1)
        self.assertEqual(report["summary"]["formatsNotRun"], 1)
        self.assertEqual(report["summary"]["testTotalsComplete"], False)


if __name__ == "__main__":
    unittest.main()
