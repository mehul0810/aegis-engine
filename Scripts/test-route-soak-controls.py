"""Negative controls for the route monitor. Only a task-owned sleeper is killed."""
from pathlib import Path
import runpy
import tempfile
import unittest

monitor = runpy.run_path(str(Path(__file__).with_name("test-route-soak.py")))


class SoakControls(unittest.TestCase):
    def test_limits(self):
        rows = [[i, 10*i, 390, 1, 2, 1, 2, 1024, 1000, 4] for i in range(1, 31)]
        summarize = monitor["summarize"]
        summarize(rows)
        with self.assertRaises(ValueError):
            summarize(rows[:-1])
        for count in (383, 384, 389, 391):
            with self.subTest(count=count), self.assertRaises(ValueError):
                summarize([row[:2] + [count] + row[3:] for row in rows])
        for column, value in ((0, 0), (2, 0), (3, 34), (5, 34), (6, float("nan")),
                              (7, 70 << 20), (8, 40 << 20), (9, 13)):
            altered = [row.copy() for row in rows]
            for row in (altered[-5:] if column >= 7 else altered[:1]):
                row[column] = value
                if column in (3, 5):
                    row[column+1] = value
            with self.subTest(column=column), self.assertRaises(ValueError):
                summarize(altered)

    def test_hung_child(self):
        with tempfile.TemporaryDirectory() as scratch:
            sleeper = Path(scratch) / "sleeper"
            sleeper.write_text("#!/bin/sh\nexec /bin/sleep 30\n")
            sleeper.chmod(0o700)
            with self.assertRaises(TimeoutError):
                monitor["watch"](sleeper)


if __name__ == "__main__":
    unittest.main()
