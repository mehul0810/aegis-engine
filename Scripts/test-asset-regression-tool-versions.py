#!/usr/bin/env python3
"""Check runner dispatch with version-reporting tool stubs, not real fixtures."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
RUNNER = ROOT / "Scripts/run-asset-regressions.sh"

PYTHON_STUB = """#!/bin/bash
case "$1" in
  --version) echo "Python 3.13.13" ;;
  *test-asset-pipeline-report.py) echo "FIXTURE NOT RUN: asset report"; exit 1 ;;
  *test-blender-rig-export.py) echo "FIXTURE NOT RUN: blender rig"; exit 1 ;;
  *test-usd-skel-compiler.py) echo "FIXTURE NOT RUN: USD rig"; exit 1 ;;
  *) echo "Unexpected Python invocation" >&2; exit 2 ;;
esac
"""

BLENDER_STUB = """#!/bin/bash
if [[ "$1" == "--version" ]]; then
    printf 'Blender %s\\n' "$MOCK_BLENDER_VERSION"
    exit 0
fi
echo "Blender fixture must run through the Python stub" >&2
exit 2
"""

USD_STUB = """#!/bin/bash
if [[ "$1" == "-c" ]]; then
    case "$MOCK_USD_VERSION" in
        supported) echo "TOOL usd=26.08 python=3.13.13"; exit 0 ;;
        unsupported) echo "UNSUPPORTED OpenUSD (0, 99, 0); expected 26.08"; exit 1 ;;
    esac
fi
echo "FIXTURE NOT RUN: USD rig"
exit 1
"""


class AssetToolVersionRunnerTests(unittest.TestCase):
    def run_runner(self, blender=None, usd=None, matrix=False):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        root = Path(temporary.name)
        tools = root / "tools"
        tools.mkdir()
        products = root / "release"
        products.mkdir()
        (tools / "python3").write_text(PYTHON_STUB, encoding="utf-8")
        (tools / "blender").write_text(BLENDER_STUB, encoding="utf-8")
        (tools / "usd-python").write_text(USD_STUB, encoding="utf-8")
        for path in tools.iterdir():
            path.chmod(0o755)

        environment = os.environ.copy()
        environment["PATH"] = f"{tools}{os.pathsep}{environment['PATH']}"
        environment.pop("BLENDER", None)
        environment.pop("USD_PYTHON", None)
        if blender is not None:
            blender_executable = tools / "blender" if blender != "missing" else tools / "missing-blender"
            environment["BLENDER"] = str(blender_executable)
            environment["MOCK_BLENDER_VERSION"] = blender
        if usd is not None:
            usd_executable = tools / "usd-python" if usd != "missing" else tools / "missing-usd-python"
            environment["USD_PYTHON"] = str(usd_executable)
            environment["MOCK_USD_VERSION"] = usd

        result = subprocess.run(
            ["bash", str(RUNNER), *(["--matrix"] if matrix else []), str(products)],
            cwd=ROOT,
            env=environment,
            capture_output=True,
            text=True,
            check=False,
        )
        output = result.stdout + result.stderr
        self.assertEqual(result.returncode, 1, output)
        self.assertIn("FIXTURE NOT RUN: asset report", output)
        self.assertNotIn("PASS ", output)
        return output

    def test_supported_versions_are_reported_before_fixture_dispatch(self):
        output = self.run_runner("5.3.0", "supported")
        self.assertIn("TOOL blender=5.3.0", output)
        self.assertIn("TOOL usd=26.08 python=3.13.13", output)
        self.assertIn("FIXTURE NOT RUN: blender rig", output)
        self.assertIn("FIXTURE NOT RUN: USD rig", output)

    def test_matrix_requires_exact_patch_and_both_tools(self):
        output = self.run_runner("5.3.1", "supported", matrix=True)
        self.assertIn("matrix requires Blender 5.3.0", output)
        self.assertNotIn("FIXTURE NOT RUN: blender rig", output)
        self.assertIn("FAIL incomplete matrix", self.run_runner(matrix=True))
        output = self.run_runner("5.3.0", "supported", matrix=True)
        self.assertIn("FIXTURE NOT RUN: blender rig", output)
        self.assertIn("FIXTURE NOT RUN: USD rig", output)

    def test_unsupported_blender_is_rejected_before_its_fixture(self):
        output = self.run_runner("6.0.0", "supported")
        self.assertIn("FAIL blender-rig-export: expected Blender 5.3.x, found 6.0.0", output)
        self.assertNotIn("FIXTURE NOT RUN: blender rig", output)
        self.assertIn("FIXTURE NOT RUN: USD rig", output)

    def test_unsupported_openusd_is_rejected_before_its_fixture(self):
        output = self.run_runner("5.3.0", "unsupported")
        self.assertIn("UNSUPPORTED OpenUSD (0, 99, 0); expected 26.08", output)
        self.assertIn("FAIL usd-skel-compiler: expected OpenUSD 26.08 with pxr available", output)
        self.assertNotIn("FIXTURE NOT RUN: USD rig", output)
        self.assertIn("FIXTURE NOT RUN: blender rig", output)

    def test_missing_requested_executables_fail_their_lanes(self):
        blender_output = self.run_runner("missing", "supported")
        self.assertIn("FAIL blender-rig-export: could not read the Blender version", blender_output)
        self.assertNotIn("FIXTURE NOT RUN: blender rig", blender_output)

        usd_output = self.run_runner("5.3.0", "missing")
        self.assertIn("FAIL usd-skel-compiler: expected OpenUSD 26.08 with pxr available", usd_output)
        self.assertNotIn("FIXTURE NOT RUN: USD rig", usd_output)

    def test_omitted_optional_tools_are_reported_as_skipped(self):
        output = self.run_runner()
        self.assertIn("SKIP blender-rig-export (BLENDER path not supplied)", output)
        self.assertIn("SKIP usd-skel-compiler (USD_PYTHON path not supplied)", output)
        self.assertNotIn("FIXTURE NOT RUN: blender rig", output)
        self.assertNotIn("FIXTURE NOT RUN: USD rig", output)


if __name__ == "__main__":
    unittest.main()
