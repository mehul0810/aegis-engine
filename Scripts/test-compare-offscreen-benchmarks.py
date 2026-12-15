"""Run comparison regressions with Python 3.8+; no external packages or GPU."""

from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

TOOL = Path(__file__).with_name("compare-offscreen-benchmarks.py")
RUN = """AEGIS native offscreen smoke benchmark | Apple M1 | 3840×2160
Path: direct SDR
Walk → enter → drive → goal: passed. Metal readback: nonempty and changed with view.
GPU: median 1.00 ms | p95 2.10 | p99 2.20 | max 2.30 | over 33.33 ms: 0/240
CPU submission + GPU wait: median 2.00 ms | p95 3.00 | p99 4.00 | max 5.00 | over 33.33 ms: 0/240
"""


class ComparisonTest(unittest.TestCase):
    def compare(self, candidate, baseline=RUN, *options):
        with tempfile.TemporaryDirectory() as directory:
            before = Path(directory, "before")
            after = Path(directory, "after")
            before.write_text(baseline, encoding="utf-8")
            after.write_text(candidate, encoding="utf-8")
            return subprocess.run([sys.executable, str(TOOL), str(before), str(after), *options],
                                  capture_output=True, text=True, check=False)

    def test_optional_p95_noise_band(self):
        for before, after in [("2.10", "2.20"), ("3.00", "3.10")]:
            candidate = RUN.replace(before, after)
            self.assertEqual(self.compare(candidate, RUN, "--p95-noise-ms", "0.1").returncode, 0)
            failed = self.compare(candidate, RUN, "--p95-noise-ms", "0.09")
            self.assertEqual(failed.returncode, 1)
            self.assertIn("REGRESSION", failed.stdout)
        precise = self.compare(RUN.replace("2.10", "2.104"), RUN, "--p95-noise-ms", "0")
        self.assertEqual(precise.returncode, 1)
        narrow = self.compare(RUN.replace("2.10", "2.20"), RUN, "--p95-noise-ms", "0.099999999999999999")
        self.assertEqual(narrow.returncode, 1)
        for bad in ("nan", "inf", "-1", "bad", "-1e-400"):
            self.assertEqual(self.compare(RUN, RUN, "--p95-noise-ms", bad).returncode, 2)

    def test_matching_logs_report_gpu_and_wall_deltas(self):
        output = self.compare(RUN.replace("2.20", "2.25").replace("5.00", "4.50").replace("2.30 | over", "40.00 | over").replace("0/240", "2/240", 1))
        self.assertEqual(output.returncode, 0)
        self.assertIn("p99: 2.20 → 2.25 ms (+0.05 ms)", output.stdout)
        self.assertIn("max: 5.00 → 4.50 ms (-0.50 ms)", output.stdout)
        self.assertIn("frames over 33.33 ms: 0 → 2 of 240", output.stdout)
        self.assertIn("do not establish display FPS", output.stdout)

    def test_rejects_unmatched_workloads(self):
        for old, new in [("Apple M1", "Apple M1 Max"), ("3840", "1280"),
                         ("direct SDR", "HDR scene + SDR resolve"), ("/240", "/120")]:
            with self.subTest(new=new):
                output = self.compare(RUN.replace(old, new))
                self.assertEqual(output.returncode, 2)
                self.assertIn("logs must match", output.stderr)

    def test_camera_mode_is_explicit_and_legacy_logs_remain_compatible(self):
        legacy = RUN.replace("Path: direct SDR", "Path: direct SDR\nCamera: legacy")
        continuity = legacy.replace("Camera: legacy", "Camera: continuity")
        self.assertEqual(self.compare(legacy).returncode, 0)
        self.assertEqual(self.compare(continuity).returncode, 2)
        self.assertEqual(self.compare(continuity, continuity).returncode, 0)
        self.assertEqual(self.compare(legacy + "Camera: legacy\n").returncode, 2)
        self.assertEqual(self.compare(legacy.replace("Camera: legacy", "Camera: unknown")).returncode, 2)

    def test_rejects_truncated_overlong_mixed_and_invalid_logs(self):
        for log in [RUN.split("GPU:")[0], RUN + RUN, RUN + " " * 65_536,
                    RUN.replace("0/240", "241/240"), RUN.replace("2.20", "1.20"),
                    RUN.replace("0/240", "0/220", 1)]:
            with self.subTest(log_size=len(log)):
                self.assertEqual(self.compare(log).returncode, 2)


if __name__ == "__main__":
    unittest.main()
