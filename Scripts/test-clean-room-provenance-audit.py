#!/usr/bin/env python3
"""Source-only negative controls for the independently anchored pristine-tree audit."""
import hashlib
import json
import os
from pathlib import Path
import runpy
import tempfile
import unittest

CREATE = Path(__file__).resolve().with_name("create-clean-room-game.py")
MODULE = runpy.run_path(str(CREATE))
AUDIT = MODULE["audit_provenance"]
SOURCE = CREATE.parents[1] / "Examples/CleanRoomGame/Recipe"


def digest(data):
    return hashlib.sha256(data).hexdigest()


class SourceAudit(unittest.TestCase):
    def test_pristine_anchor_and_mutation_controls(self):
        before = Path.cwd()
        with tempfile.TemporaryDirectory() as temporary:
            try:
                os.chdir(temporary)
                root = Path("Game")
                sources = root / "Sources/CleanRoomGame"
                sources.mkdir(parents=True)
                for leaf in ("mesh-9.json", "scene.json", "Game.swift", "RouteGoal.swift"):
                    (sources / leaf).write_text(leaf)
                for leaf in ("Package.swift", "Package.resolved"):
                    (root / leaf).write_bytes((SOURCE / (leaf + ".in")).read_bytes())
                (root / "assets.json").write_text("{}")
                (root / "drive.json").write_bytes((SOURCE / "drive.json").read_bytes())
                files = {str(p.relative_to(root)): digest(p.read_bytes())
                         for p in root.rglob("*") if p.is_file()}
                record = {"schemaVersion": 1, "scope": "engine_owned_headless_drive",
                          "pins": MODULE["checked_pins"](root), "filesSHA256": files}
                receipt = root / "provenance.json"
                original = MODULE["json_bytes"](record)
                anchor = digest(original)
                receipt.write_bytes(original)
                self.assertEqual(AUDIT("Game", anchor)["verifiedFileCount"], len(files))
                self.assertEqual(AUDIT("Game", anchor)["evidence"], "pristine_source_bytes_only")
                receipt.write_bytes(original + b" ")
                with self.assertRaises(ValueError):
                    AUDIT("Game", anchor)
                receipt.write_bytes(original)
                leaf = sources / "Game.swift"
                pristine = leaf.read_bytes()
                leaf.write_bytes(b"changed")
                with self.assertRaises(ValueError):
                    AUDIT("Game", anchor)
                leaf.write_bytes(pristine)
                unexpected = root / "extra"
                unexpected.write_text("unrelated")
                with self.assertRaises(ValueError):
                    AUDIT("Game", anchor)
                unexpected.unlink()
                leaf.unlink()
                outside = Path("outside")
                outside.write_bytes(pristine)
                leaf.symlink_to(outside.resolve())
                with self.assertRaises(OSError):
                    AUDIT("Game", anchor)
                leaf.unlink()
                os.link(outside, leaf)
                with self.assertRaises(ValueError):
                    AUDIT("Game", anchor)
                leaf.unlink()
                leaf.write_bytes(pristine)
                record["filesSHA256"]["../outside"] = digest(pristine)
                traversal = MODULE["json_bytes"](record)
                receipt.write_bytes(traversal)
                with self.assertRaises(ValueError):
                    AUDIT("Game", digest(traversal))
                receipt.write_bytes(original)
                self.assertEqual(AUDIT("Game", anchor)["verifiedFileCount"], len(files))
            finally:
                os.chdir(before)


if __name__ == "__main__":
    unittest.main()
