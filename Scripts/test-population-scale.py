"""Opt-in headless release benchmark. Keep failures and raw timing distributions."""
from hashlib import sha256
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

DEMO = Path(sys.argv.pop(1)).resolve()


class PopulationScale(unittest.TestCase):
    def run_demo(self, *args, success=True):
        result = subprocess.run([DEMO, "--living-world-check", "--population", *args],
                                text=True, capture_output=True, timeout=90)
        if result.stdout:
            print(result.stdout.strip(), flush=True)
        self.assertEqual(result.returncode, 0 if success else 1, result.stderr)
        if not success:
            self.assertFalse(result.stdout)
            return
        row = json.loads(result.stdout)
        self.assertEqual([row[key] for key in ("nearby", "activeIncludingNearby", "background",
                         "regional", "vehicles", "warmup", "measuredTicks", "totalVisits", "identityExchanges",
                         "paths", "poses", "vehicleSteps")],
                         [50, 500, 10000, 100000, 100, 120, 600, 600040, 12, 36000, 36000, 72000])
        self.assertTrue(0 < row["cpuP50MS"] <= row["cpuP95MS"] <= row["cpuP99MS"] <= row["cpuMaxMS"])
        self.assertGreater(row["peakRSSBytes"], 0)
        self.assertEqual(row["withinBudget"], row["cpuP95MS"] <= 4 and row["peakRSSBytes"] <= 512 << 20)
        if "--scan" not in args:
            self.assertTrue(row["withinBudget"])
        return row

    def test_paired_release_runs(self):
        reference = None
        for mode in ("scan", "indexed", "indexed", "scan", "scan", "indexed"):
            row = self.run_demo("--scan") if mode == "scan" else self.run_demo()
            self.assertEqual(row["mode"], mode)
            self.assertRegex(row["stateSHA256"], r"^[0-9a-f]{64}$")
            reference = reference or row["stateSHA256"]
            self.assertEqual(reference, row["stateSHA256"])

    def test_background_persistence(self):
        with tempfile.TemporaryDirectory() as root:
            folder = Path(root) / "private-background"
            record = self.run_demo("--record", folder)
            self.assertEqual(record["backgroundResumed"], 10000)
            path, = folder.iterdir()
            original = path.read_bytes()
            self.run_demo("--record", folder, success=False)
            self.assertEqual(path.read_bytes(), original)
            for bad in (original[:-1], original[:-33] + bytes([original[-33] ^ 1])):
                if len(bad) == len(original) - 32:
                    bad += sha256(bad).digest()
                path.write_bytes(bad)
                self.run_demo("--restore", folder, success=False)
                self.assertEqual(path.read_bytes(), bad)
            path.write_bytes(original)
            restored = self.run_demo("--restore", folder)
            self.assertEqual(restored["backgroundResumed"], 10000)
            self.assertRegex(restored["resumedSHA256"], r"^[0-9a-f]{64}$")
            self.assertEqual(restored["resumedSHA256"], record["resumedSHA256"])
            self.assertEqual(restored["stateSHA256"], record["stateSHA256"])
            self.assertEqual(path.read_bytes(), original)


if __name__ == "__main__":
    unittest.main()
