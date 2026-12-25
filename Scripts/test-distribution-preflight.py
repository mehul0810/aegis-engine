#!/usr/bin/env python3
"""Synthetic read-only metadata controls; never invokes signing tools or an app."""
from pathlib import Path
import plistlib
import runpy
import sys
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / "Samples/PinnedScene/Scripts/preflight-distribution-app.py"
sys.path.insert(0, str(SCRIPT.parent))
MODULE = runpy.run_path(str(SCRIPT))
PREFLIGHT = MODULE["preflight"]
ERROR = MODULE["PhaseError"]


def fixture(root):
    app = root / "Fixture.app"
    macos = app / "Contents/MacOS"
    macos.mkdir(parents=True)
    (macos / "Fixture").write_bytes(b"synthetic-not-an-executable")
    (app / "Contents/Resources").mkdir()
    (app / "Contents/Info.plist").write_bytes(plistlib.dumps({
        "CFBundlePackageType": "APPL", "CFBundleExecutable": "Fixture",
        "CFBundleIdentifier": "example.fixture", "LSMinimumSystemVersion": "14.0",
    }))
    return app


def phase(label, command, **kwargs):
    if label == "app architecture":
        return "arm64"
    if label == "app deployment metadata":
        return "minos 14.0"
    if label == "local signature verification":
        return ""
    if label == "local signature metadata":
        return "CodeDirectory v=20500 size=123 flags=0x10000(runtime)\nAuthority=Developer ID Application: private-name\nTeamIdentifier=private-team"
    if label == "local entitlement metadata":
        return plistlib.dumps({"com.apple.security.get-task-allow": True, "application-identifier": "private-app"}).decode()
    raise AssertionError(label)


class PreflightTests(unittest.TestCase):
    def test_manifest_anchor_and_reports_do_not_authorize_distribution(self):
        with tempfile.TemporaryDirectory() as temporary:
            app = fixture(Path(temporary))
            first = PREFLIGHT(app, phase=phase)
            self.assertFalse(first["anchorMatched"])
            self.assertTrue(first["localSignatureVerified"])
            self.assertTrue(first["signature"]["hardenedRuntime"])
            self.assertEqual(first["signature"]["kind"], "developer-id-application")
            self.assertEqual(first["entitlements"]["reviewFlags"], ["com.apple.security.get-task-allow"])
            for key in ("distributionAuthorized", "notarizationVerified", "gatekeeperVerified", "minimumOSRuntimeVerified"):
                self.assertFalse(first[key])
            self.assertNotIn("private-", repr(first))
            reread = PREFLIGHT(app, first["appManifestSHA256"], phase=phase)
            self.assertTrue(reread["anchorMatched"])
            calls = []
            with self.assertRaises(ERROR):
                PREFLIGHT(app, "f" * 64, phase=lambda *args, **kwargs: calls.append(args))
            self.assertEqual(calls, [])
            (app / "Contents/MacOS/Fixture").write_bytes(b"changed")
            with self.assertRaises(ERROR):
                PREFLIGHT(app, first["appManifestSHA256"], phase=phase)

    def test_metadata_and_mutation_failures(self):
        with tempfile.TemporaryDirectory() as temporary:
            app = fixture(Path(temporary))
            with self.assertRaises(ERROR):
                PREFLIGHT(app, phase=lambda label, command, **kwargs: "x86_64")
            def mutable(label, command, **kwargs):
                if label == "local signature verification":
                    (app / "Contents/MacOS/Fixture").write_bytes(b"changed while inspected")
                return phase(label, command, **kwargs)
            with self.assertRaises(ERROR):
                PREFLIGHT(app, phase=mutable)
            self.assertEqual(MODULE["signature_metadata"]("Signature=adhoc")["kind"], "ad-hoc")
            self.assertFalse(MODULE["entitlement_metadata"]("not plist")["available"])
            self.assertFalse(MODULE["entitlement_metadata"]('<?xml version="1.0"?><plist><dict>')["available"])

    def test_symlink_is_not_a_flat_reviewable_bundle(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            app = fixture(root)
            (app / "Contents/Resources/link").symlink_to(root)
            with self.assertRaises(ERROR):
                PREFLIGHT(app, phase=phase)


if __name__ == "__main__":
    unittest.main()
