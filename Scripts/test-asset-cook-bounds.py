#!/usr/bin/env python3
"""Focused authoring-boundary controls, not native compiler measurements."""
import hashlib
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
    def test_read_and_hash_fail_closed_when_file_changes(self):
        readers = (MODULE["read_regular_file"], MODULE["hash_regular_file"])
        original_read = os.read
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "source.gltf"
            for function in readers:
                for replacement in (b"x", b"abcd" * 2):
                    with self.subTest(reader=function.__name__, replacement=replacement):
                        path.write_bytes(b"abcd")
                        first = True

                        def mutate_after_read(descriptor, length):
                            nonlocal first
                            data = original_read(descriptor, length)
                            if first:
                                first = False
                                path.write_bytes(replacement)
                            return data

                        with patch.object(os, "read", side_effect=mutate_after_read):
                            with self.assertRaisesRegex(ERROR, "file changed while reading"):
                                function(path, 64, "fixture")

    def test_hash_rejects_symlink_and_preserves_normal_digest(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            source = root / "file"
            source.write_bytes(b"gltf")
            alias = root / "alias"
            alias.symlink_to(source)
            self.assertEqual(MODULE["hash_regular_file"](source, 64, "fixture"),
                             hashlib.sha256(b"gltf").hexdigest())
            with self.assertRaises(ERROR):
                MODULE["hash_regular_file"](alias, 64, "fixture")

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
