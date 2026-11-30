"""Check malformed demo arguments fail before a window is opened."""

from pathlib import Path
import json
import subprocess
import sys
import unittest

DEMO = Path(sys.argv.pop(1)).resolve()


class DemoArgumentsTest(unittest.TestCase):
    def test_headless_hardware_report(self):
        result = subprocess.run([str(DEMO), "--hardware-report"], check=True,
                                capture_output=True, text=True, timeout=5)
        report = json.loads(result.stdout)
        self.assertEqual(report["schemaVersion"], 1)
        self.assertGreater(report["activeLogicalCPUCount"], 0)
        self.assertGreater(report["physicalMemoryBytes"], 0)
        self.assertNotIn("requestedFPS", report)
        self.assertNotIn("measuredFPS", report)

    def test_invalid_arguments_fail_with_usage(self):
        cases = [["--fps"], ["--fps", "121"], ["--fps", "0"],
                 ["--fps", "--window-smoke"], ["--record-presentation"],
                 ["--record-presentation", "--window-smoke"],
                 ["--fps", "30", "--fps", "60"], ["--window-smoke", "--window-smoke"],
                 ["--camera-continuity", "--camera-continuity"], ["--material-lab", "--material-lab"],
                 ["--mapped-material-lab", "--mapped-material-lab"],
                 ["--shadow-lab", "--shadow-lab"],
                 ["--filtered-shadows"], ["--shadow-lab", "--filtered-shadows", "--filtered-shadows"],
                 ["--environment-lab", "--environment-lab"],
                 ["--frustum-culling", "--frustum-culling"],
                 ["--material-lab", "--mapped-material-lab"], ["--mapped-material-lab", "--material-lab"],
                 ["--instanced-materials", "--instanced-materials"],
                 ["--frontage-lab", "--frontage-lab"], ["--hdr-resolve", "--hdr-resolve"],
                 ["--gallery-controls"], ["--gallery-controls", "--gallery-controls"],
                 ["--mesh-gallery"], ["--mesh-gallery", "left.mesh.json"],
                 ["--mesh-gallery", "left.mesh.json", "--window-smoke"],
                 ["--mesh-gallery", "left.mesh.json", "right.mesh.json", "--camera-continuity"],
                 ["--hardware-report", "--window-smoke"], ["--unexpected"]]
        for arguments in cases:
            with self.subTest(arguments=arguments):
                result = subprocess.run([str(DEMO), *arguments], capture_output=True, text=True, timeout=5)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("Usage: aegis-demo", result.stderr)


if __name__ == "__main__":
    unittest.main()
