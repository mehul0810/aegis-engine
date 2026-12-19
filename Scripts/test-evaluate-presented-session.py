#!/usr/bin/env python3
"""Synthetic checks only. No display or hardware qualification."""
import json
from pathlib import Path
import runpy
import tempfile
import unittest

evaluate = runpy.run_path(str(Path(__file__).with_name("evaluate-presented-session.py")))["evaluate"]


class SessionTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.profile = Path(folder.name) / "profile"
        self.trace = Path(folder.name) / "trace"
        self.profile.write_text(json.dumps(dict(schemaVersion=1, framesPerLap=16,
            minimumFPS=30, peakResidentBytes=2000, growthBytes=10, p99FrameMS=33.34)))
        self.rows = [dict(lap=i+1, timestamps=[1 + (16*i+j)/32 for j in range(16)],
                          residentBytes=700, gpuBytes=900) for i in range(31)]

    def score(self, rss=1000):
        self.trace.write_text("".join(json.dumps(row)+"\n" for row in self.rows))
        return evaluate(self.profile, self.trace, 15, rss)

    def test_boundaries_and_separate_gpu(self):
        result = self.score()
        self.assertFalse(result["promotion"])
        self.assertEqual(result["failed"], [])
        self.assertEqual(result["frames"], 496)
        self.assertEqual(result["p99FrameMS"], 31.25)
        self.assertEqual(result["fps"], 32)
        self.assertEqual(result["intervalsOverP99Limit"], 0)
        self.assertEqual(result["longestOverLimitRun"], 0)
        self.assertEqual(result["firstWorstFrame"], 2)
        self.assertEqual(result["peakResidentBytes"], 1000)

    def test_interlap_stalls_and_growth(self):
        for index, row in enumerate(self.rows):
            row["timestamps"] = [t + index/8 for t in row["timestamps"]]
        self.rows[-1]["residentBytes"] += 11
        self.assertCountEqual(self.score(2001)["failed"],
                              ["minimumFPS", "p99FrameMS", "growthBytes", "peakResidentBytes"])

    def test_missing_duplicate_reversed_and_invalid_stamps(self):
        for bad in [0, True, float("nan"), float("inf"), 1.46875, 1.1]:
            self.rows[1]["timestamps"][0] = bad
            with self.assertRaises(ValueError):
                self.score()
        self.rows.pop(1)
        with self.assertRaises(ValueError):
            self.score()

    def test_first_zero_callback_is_rejected_before_scoring(self):
        self.rows[0]["timestamps"][0] = 0
        with self.assertRaises(ValueError):
            self.score()

    def test_isolated_slow_frames_across_laps_remain_visible_below_p99(self):
        # Three late deliveries, two consecutive across a lap boundary.
        for lap, row in enumerate(self.rows):
            for i in range(16):
                frame = lap * 16 + i + 1
                row["timestamps"][i] += sum(frame >= f for f in (16, 17, 40)) / 16
        result = self.score()
        self.assertEqual(result["failed"], [])
        self.assertEqual(result["p99FrameMS"], 31.25)
        self.assertEqual(result["maxFrameMS"], 93.75)
        self.assertEqual(result["intervalsOverP99Limit"], 3)
        self.assertEqual(result["longestOverLimitRun"], 2)
        self.assertEqual(result["firstWorstFrame"], 16)

    def test_short_and_truncated(self):
        self.rows.pop()
        with self.assertRaises(ValueError):
            self.score()
        self.trace.write_bytes(b'{"lap":1}')
        with self.assertRaises(ValueError):
            evaluate(self.profile, self.trace, 15, 1000)


if __name__ == "__main__":
    unittest.main()
