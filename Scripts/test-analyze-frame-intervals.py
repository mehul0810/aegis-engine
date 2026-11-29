"""Regress the normalized interval analyzer without a GPU or third-party packages."""

from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

TOOL = Path(__file__).with_name("analyze-frame-intervals.py")


class IntervalAnalysisTest(unittest.TestCase):
    def analyze(self, content, *arguments):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory, "intervals.txt")
            path.write_bytes(content)
            return subprocess.run([sys.executable, str(TOOL), str(path), *arguments],
                                  capture_output=True, text=True, check=False)

    def test_nearest_rank_and_budget(self):
        data = b"\n".join(str(i).encode("ascii") for i in range(100, 0, -1)) + b"\n"
        output = self.analyze(data)
        self.assertEqual(output.returncode, 0)
        self.assertIn("Presentation intervals: 100", output.stdout)
        self.assertIn("p50: 50.000 ms | p95: 95.000 ms | p99: 99.000 ms | max: 100.000 ms", output.stdout)
        self.assertIn("Over 1000/60 ms: 84/100", output.stdout)
        self.assertIn("capture validity", output.stdout)

    def test_small_sample_and_budget_boundary(self):
        output = self.analyze(b"0\n16.666666666666664\n16.66666666666667\n")
        self.assertEqual(output.returncode, 0)
        self.assertIn("p50: 16.667 ms | p95: 16.667 ms | p99: 16.667 ms", output.stdout)
        self.assertIn("Over 1000/60 ms: 1/3", output.stdout)

    def test_rounding_near_budget_does_not_imply_low_average_cadence(self):
        output = self.analyze(b"16.666666\n16.666667\n16.666667\n")
        self.assertEqual(output.returncode, 0)
        self.assertIn("Over 1000/60 ms: 2/3", output.stdout)
        self.assertIn("Over 1.5 × (1000/60) ms (diagnostic; not pass/fail): 0/3", output.stdout)
        self.assertIn("Sampled average cadence: 60 intervals/s", output.stdout)
        self.assertIn("counts use parsed values before display rounding", output.stdout)
        self.assertIn("not whole-run FPS", output.stdout)

    def test_large_gap_and_exact_threshold(self):
        output = self.analyze(b"16\n16\n50\n25\n25.000001\n")
        self.assertEqual(output.returncode, 0)
        self.assertIn("Over 1000/60 ms: 3/5", output.stdout)
        self.assertIn("Over 1.5 × (1000/60) ms (diagnostic; not pass/fail): 2/5", output.stdout)

    def test_zero_tiny_and_huge_durations_are_not_misreported(self):
        zero = self.analyze(b"0\n0\n")
        self.assertEqual(zero.returncode, 0)
        self.assertIn("Sampled average cadence: unavailable", zero.stdout)
        self.assertIn("Zero-duration intervals: 2", zero.stdout)

        tiny = self.analyze(b"0." + b"0" * 309 + b"1\n")
        self.assertEqual(tiny.returncode, 0)
        self.assertIn("Sampled average cadence: unavailable", tiny.stdout)

        huge = self.analyze((b"1" + b"0" * 308 + b"\n") * 2)
        self.assertEqual(huge.returncode, 0)
        self.assertIn("Sampled average cadence: 1e-305 intervals/s", huge.stdout)
        self.assertNotIn("Sampled average cadence: 0 intervals/s", huge.stdout)

    def test_accepts_maximum_sample_count(self):
        output = self.analyze(b"0\n" * 100_000)
        self.assertEqual(output.returncode, 0)
        self.assertIn("Presentation intervals: 100000", output.stdout)

    def test_selects_budget_for_target_fps(self):
        for fps, expected in [(30, 1), (60, 3), (75, 4), (120, 5)]:
            with self.subTest(fps=fps):
                output = self.analyze(b"8\n9\n16\n17\n33\n34\n", "--fps", str(fps))
                self.assertEqual(output.returncode, 0)
                self.assertIn(f"Over 1000/{fps} ms: {expected}/6", output.stdout)

    def test_rejects_invalid_target_fps(self):
        for fps in ("29", "121", "0", "60.5", "nan"):
            with self.subTest(fps=fps):
                output = self.analyze(b"16\n", "--fps", fps)
                self.assertEqual(output.returncode, 2)
                self.assertIn("FPS must be an integer between 30 and 120", output.stderr)

    def test_rejects_invalid_or_oversized_input(self):
        invalid = [b"", b"\n", b"1\n\n2", b"1\v2", b"-1", b"nan", b"inf", b"1e3", b"1,2",
                   b" 1", b"\xff", b"9" * 400, b"0\n" * 100_001, b"0" * 1_048_577]
        for data in invalid:
            with self.subTest(data=data[:20], size=len(data)):
                output = self.analyze(data)
                self.assertEqual(output.returncode, 2)
                self.assertIn("Cannot analyze:", output.stderr)

    def test_missing_file(self):
        with tempfile.TemporaryDirectory() as directory:
            output = subprocess.run([sys.executable, str(TOOL), str(Path(directory, "missing"))],
                                    capture_output=True, text=True, check=False)
        self.assertEqual(output.returncode, 2)
        self.assertIn("Cannot analyze:", output.stderr)


if __name__ == "__main__":
    unittest.main()
