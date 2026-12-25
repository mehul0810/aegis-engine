#!/usr/bin/env python3
"""Focused authoring-boundary controls, not native compiler measurements."""
import os
from pathlib import Path
import runpy
import tempfile
import unittest
from unittest.mock import patch

MODULE = runpy.run_path(str(Path(__file__).resolve().with_name("compile-asset-manifest.py")))
ERROR = MODULE["ManifestError"]
READ = MODULE["read_manifest_source"]
COOK = MODULE["compile_pack"]


class CookBounds(unittest.TestCase):
    def test_descriptor_walk_rejects_intermediate_symlink_and_bounded_leaf(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary) / "inputs"
            root.mkdir()
            (root / "nested").mkdir()
            (root / "nested" / "mesh.gltf").write_bytes(b"gltf")
            outside = Path(temporary) / "outside"
            outside.mkdir()
            (outside / "mesh.gltf").write_bytes(b"outside")
            (root / "escape").symlink_to(outside, target_is_directory=True)
            fd = os.open(root, os.O_RDONLY | os.O_DIRECTORY)
            try:
                self.assertEqual(READ(fd, "nested/mesh.gltf", 4, "fixture"), b"gltf")
                with self.assertRaises(ERROR):
                    READ(fd, "nested/mesh.gltf", 3, "fixture")
                with self.assertRaises(ERROR):
                    READ(fd, "escape/mesh.gltf", 64, "fixture")
            finally:
                os.close(fd)

    def test_phase_cap_and_failure_remove_staged_source(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            source = root / "source.gltf"
            output = root / "out.mesh.json"
            asset = {"id": "fixture", "source": "fixture.gltf"}
            cap = MODULE["MAX_COMPILER_DIAGNOSTIC_BYTES"]
            calls = []

            def reject(*args, **kwargs):
                calls.append(kwargs)
                raise MODULE["PhaseOutputLimit"]("fixture", cap)

            # runpy functions use their own globals dictionary.
            with patch.dict(COOK.__globals__, {"run_phase": reject}):
                with self.assertRaisesRegex(ERROR, "diagnostic output exceeded"):
                    COOK(Path("/unused-compiler"), asset, source, b"gltf", output)
            self.assertFalse(source.exists())
            self.assertFalse(output.exists())
            self.assertEqual(calls[0]["max_stdout_bytes"], cap)
            self.assertEqual(calls[0]["timeout"], 120)
            self.assertEqual(calls[0]["stderr_target"], MODULE["subprocess"].STDOUT)


if __name__ == "__main__":
    unittest.main()
