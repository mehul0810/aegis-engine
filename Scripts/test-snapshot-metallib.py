"""Exercise the standalone CLI with the installed Metal compiler. No GPU or SwiftPM needed."""

import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
TOOL = ROOT / "Scripts/snapshot-metallib.py"
SOURCE = Path("Shaders/Geometry/Street.metal")
LOADER = ROOT / "Sources/Render/SceneSnapshotShaderLibraryLoader.swift"
LIBRARY = "SceneSnapshot.metallib"
MANIFEST = "SceneSnapshot.json"


def invoke(*args, tool=TOOL, env=None):
    return subprocess.run([sys.executable, tool, *args], capture_output=True, text=True, env=env)


def copied_builder(root):
    tool = root / "Scripts" / TOOL.name
    tool.parent.mkdir(parents=True)
    (root / SOURCE).parent.mkdir(parents=True)
    shutil.copyfile(TOOL, tool)
    shutil.copyfile(ROOT / SOURCE, root / SOURCE)
    return tool


def loader_pins():
    source = LOADER.read_text()
    patterns = {
        "schemaVersion": r"static let schemaVersion = (\d+)",
        "shaderABI": r"static let shaderABI = (\d+)",
        "metalTarget": r'static let metalTarget = "([^"]+)"',
        "language": r'static let language = "([^"]+)"',
        "sourceSHA256": r'static let sourceSHA256 = "([0-9a-f]{64})"',
        "librarySHA256": r'static let librarySHA256 = "([0-9a-f]{64})"',
        "library": r'static let libraryName = "([^"]+)"',
    }
    pins = {}
    for name, pattern in patterns.items():
        match = re.search(pattern, source)
        if match is None:
            raise RuntimeError(f"could not read {name} from the loader")
        pins[name] = int(match.group(1)) if name in ("schemaVersion", "shaderABI") else match.group(1)
    functions = {}
    for stage in ("vertex", "fragment"):
        match = re.search(rf'"{stage}": \[(.*?)\]', source, re.DOTALL)
        if match is None:
            raise RuntimeError(f"could not read {stage} functions from the loader")
        functions[stage] = re.findall(r'"(street_[a-z_]+)"', match.group(1))
    pins["requiredFunctions"] = functions
    manifest_name = re.search(r'static let manifestName = "([^"]+)"', source)
    if manifest_name is None:
        raise RuntimeError("could not read manifestName from the loader")
    pins["manifestName"] = manifest_name.group(1)
    return pins


class SnapshotLibraryTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        temp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(temp.cleanup)
        cls.root = Path(temp.name)
        cls.bundle = cls.root / "reference"
        result = invoke("build", cls.bundle)
        if result.returncode:
            raise RuntimeError(result.stderr)
        cls.pins = loader_pins()
        contract = json.loads((cls.bundle / MANIFEST).read_bytes())
        cls.digest = hashlib.sha256((cls.bundle / LIBRARY).read_bytes()).hexdigest()
        for name, expected in cls.pins.items():
            if name == "manifestName":
                actual = MANIFEST
            else:
                actual = contract.get(name)
            if actual != expected:
                raise RuntimeError(f"builder {name} does not match the reviewed loader pin")
        if contract["byteCount"] != len((cls.bundle / LIBRARY).read_bytes()):
            raise RuntimeError("manifest byte count does not match the built library")
        if cls.digest != cls.pins["librarySHA256"]:
            raise RuntimeError("rebuilt library differs from the independently reviewed loader digest")
        if cls.digest not in result.stdout:
            raise RuntimeError("builder omitted the reference digest")

    def setUp(self):
        temp = tempfile.TemporaryDirectory(dir=self.root)
        self.addCleanup(temp.cleanup)
        self.work = Path(temp.name)
        self.copy = self.work / "copy"
        shutil.copytree(self.bundle, self.copy)

    def check_copy(self, env=None):
        return invoke("verify", self.copy, "--expected-sha256", self.digest, env=env)

    def test_clean_rebuild_in_relocated_checkout(self):
        tool = copied_builder(self.work / "second checkout")
        output = self.work / "different name"
        result = invoke("build", output, tool=tool)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(sorted(p.name for p in output.iterdir()), sorted([LIBRARY, MANIFEST]))
        for name in (MANIFEST, LIBRARY):
            self.assertEqual((self.bundle / name).read_bytes(), (output / name).read_bytes())

    def test_offline_verification_and_renderer_symbols(self):
        result = self.check_copy(env={**os.environ, "PATH": ""})
        self.assertEqual(result.returncode, 0, result.stderr)
        functions = json.loads((self.copy / MANIFEST).read_bytes())["requiredFunctions"]
        renderer = "\n".join((ROOT / "Sources/Render" / source).read_text() for source in
                             ("SceneSnapshotRenderer.swift", "SceneRainPipeline.swift", "SceneSnapshotMotion.swift"))
        loader = LOADER.read_text()
        selected = set(re.findall(r'"(street_[a-z_]+)"', renderer))
        self.assertEqual(set(functions["vertex"] + functions["fragment"]), selected)
        self.assertEqual(set(functions["vertex"] + functions["fragment"]),
                         set(re.findall(r'"(street_[a-z_]+)"', loader)))

    def test_manifest_mismatch(self):
        manifest = self.copy / MANIFEST
        original = json.loads(manifest.read_bytes())
        for key, value in [("shaderABI", self.pins["shaderABI"] - 1), ("schemaVersion", 2), ("metalTarget", "other"),
                           ("sourceSHA256", "0" * 64), ("requiredFunctions", {})]:
            with self.subTest(field=key):
                manifest.write_text(json.dumps({**original, key: value}, sort_keys=True, indent=2) + "\n")
                self.assertIn("manifest mismatch", self.check_copy().stderr)

    def test_corrupt_library_even_with_rewritten_manifest(self):
        library = self.copy / LIBRARY
        data = bytearray(library.read_bytes())
        data[-1] ^= 1
        library.write_bytes(data)
        path = self.copy / MANIFEST
        manifest = json.loads(path.read_bytes())
        manifest["librarySHA256"] = hashlib.sha256(data).hexdigest()
        path.write_text(json.dumps(manifest, sort_keys=True, indent=2) + "\n")
        result = self.check_copy()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("independently pinned", result.stderr)

    def test_missing_oversize_and_invalid_files(self):
        for name, limit in [(MANIFEST, 4096), (LIBRARY, 8 * 1024 * 1024)]:
            path = self.copy / name
            with self.subTest(file=name):
                path.unlink()
                self.assertIn("expected a regular file", self.check_copy().stderr)
                with path.open("wb") as stream:
                    stream.truncate(limit + 1)
                self.assertIn("invalid size", self.check_copy().stderr)
                shutil.copyfile(self.bundle / name, path)
        (self.copy / LIBRARY).write_bytes(b"not a library")
        self.assertIn("invalid Metal library signature", self.check_copy().stderr)

    def test_failed_build_leaves_output_reusable(self):
        output = self.work / "new"
        result = invoke("build", output, env={**os.environ, "PATH": ""})
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(output.exists())
        tool = copied_builder(self.work / "changed")
        (tool.parents[1] / SOURCE).write_text("// different shader\n")
        self.assertIn("unreviewed", invoke("build", output, tool=tool).stderr)
        self.assertFalse(output.exists())
        self.assertIn("output already exists", invoke("build", self.copy).stderr)
        self.assertEqual(self.check_copy().returncode, 0)


if __name__ == "__main__":
    unittest.main(verbosity=2)
