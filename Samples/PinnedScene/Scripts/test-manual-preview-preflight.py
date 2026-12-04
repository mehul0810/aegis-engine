#!/usr/bin/env python3
"""Exercise the pinned sample's bounded manual-preview file preflight."""

import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[3]
FIXTURES = ROOT / "Samples" / "PinnedScene" / "Sources" / "PinnedScene" / "Fixtures"
if len(sys.argv) != 2:
    raise SystemExit("pass the built PinnedScene executable path")
EXECUTABLE = str(Path(sys.argv[1]).resolve())


def copy_fixtures(destination):
    destination.mkdir()
    for name in ("scene.json", "left.mesh.json", "right.mesh.json"):
        shutil.copyfile(FIXTURES / name, destination / name)


def recook_mesh(path, *, amount=0.05):
    pack = json.loads(path.read_text(encoding="utf-8"))
    pack["vertices"][0][0] += amount
    path.write_text(json.dumps(pack, separators=(",", ":")) + "\n", encoding="utf-8")


class ManualPreviewPreflightTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.executable = EXECUTABLE

    def invoke(self, directory):
        return subprocess.run(
            [self.executable, "--manual-preview-preflight", str(directory)],
            capture_output=True,
            text=True,
            check=False,
        )

    def test_one_recook_keeps_placements_and_unrelated_asset_within_overlap_cap(self):
        with tempfile.TemporaryDirectory(prefix="pinned-scene-preview-") as temporary:
            stage = Path(temporary) / "stage"
            copy_fixtures(stage)
            recook_mesh(stage / "left.mesh.json")
            result = self.invoke(stage)
            self.assertEqual(result.returncode, 0, result.stderr)
            report = json.loads(result.stdout)
            self.assertEqual(report["changedHandles"], [5])
            self.assertEqual(report["unchangedHandles"], [9])
            self.assertEqual(report["placedMeshes"], 3)
            self.assertLessEqual(report["overlapLogicalBytes"], report["maximumLogicalBytes"])
            self.assertGreater(report["overlapLogicalBytes"], report["stagedLogicalBytes"])

    def test_scene_changes_and_multiple_mesh_changes_are_rejected(self):
        with tempfile.TemporaryDirectory(prefix="pinned-scene-preview-") as temporary:
            stage = Path(temporary) / "stage"
            copy_fixtures(stage)
            scene = json.loads((stage / "scene.json").read_text(encoding="utf-8"))
            scene["eye"][0] = 0.25
            (stage / "scene.json").write_text(json.dumps(scene), encoding="utf-8")
            result = self.invoke(stage)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("camera, and placements unchanged", result.stderr)

            copy_fixtures(stage / "multiple")
            recook_mesh(stage / "multiple" / "left.mesh.json")
            recook_mesh(stage / "multiple" / "right.mesh.json", amount=-0.05)
            result = self.invoke(stage / "multiple")
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("only one registered mesh", result.stderr)

    def test_malformed_or_symlinked_staged_mesh_is_rejected(self):
        with tempfile.TemporaryDirectory(prefix="pinned-scene-preview-") as temporary:
            root = Path(temporary)
            malformed = root / "malformed"
            copy_fixtures(malformed)
            (malformed / "left.mesh.json").write_text('{"version":5,"vertices":[', encoding="utf-8")
            result = self.invoke(malformed)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("malformed", result.stderr)

            linked = root / "linked"
            copy_fixtures(linked)
            (linked / "left.mesh.json").unlink()
            (linked / "left.mesh.json").symlink_to(FIXTURES / "left.mesh.json")
            result = self.invoke(linked)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("regular file, not a symlink", result.stderr)


if __name__ == "__main__":
    unittest.main(argv=[sys.argv[0]])
