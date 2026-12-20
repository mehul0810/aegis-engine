"""Malformed evidence, asset and threshold controls. No GPU or external photos."""
import json
from pathlib import Path
import shutil
import tempfile
import unittest
from unittest.mock import patch

import courtyard_quality as quality


class CourtyardTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)

    def test_pack_recovery(self):
        expected = quality.check_assets()
        self.assertEqual(len(expected), 6)
        for file in quality.FIXTURES.glob("*-*.mesh.json"):
            shutil.copyfile(file, self.root/file.name)
        path = self.root/"female-greeting.mesh.json"
        original = path.read_bytes()
        for kind in ("normal", "UV", "eye", "texture", "slot", "neck", "index"):
            with self.subTest(kind=kind):
                data = json.loads(original)
                if kind == "normal":
                    data["vertices"][0][3] = 10
                elif kind == "UV":
                    data["vertices"][0][7] = 2
                elif kind == "eye":
                    i = data["indices"][data["submeshes"][1]["indexStart"]]
                    data["vertices"][i][0] += .001
                elif kind == "texture":
                    data["materials"][0]["baseColor"]["width"] = 128
                elif kind == "slot":
                    data["submeshes"][1]["material"] = 0
                elif kind == "neck":
                    next(p for p in data["vertices"] if p[1] <= 0)[0] += .1
                else:
                    data["indices"][0] = -1
                path.write_text(json.dumps(data))
                with self.assertRaises(ValueError):
                    quality.check_assets(self.root)
        path.write_bytes(original)
        self.assertEqual(expected, quality.check_assets(self.root))

    def test_coverage_and_captures(self):
        for name in quality.VIEWS + ["poolTrace", "poolTraceSRGB", "frontTrace"]:
            (self.root/(name+".png")).write_text(name)
        log = ("Home route passed\n960x540 raster\n16 frames with readback\n"
               "12 pan frames with synchronous readback 0.09 seconds\n"
               "House logical renderer resources: 67108864 bytes\n" +
               ("Portrait floor return: 800/2916 pixels\nPortrait deck sky: 825/2916 pixels\n"
                "Greeting lower face: 440/2916 pixels\n")*2)
        quality.check_route(self.root, log, quality.SMALL)
        for value in ("800", "825", "440", "2916", "67108864", "960"):
            with self.assertRaises(ValueError):
                quality.check_route(self.root, log.replace(value, "0", 1), quality.SMALL)
        (self.root/"smileM.png").write_text("portraitM")
        with self.assertRaisesRegex(ValueError, "duplicate"):
            quality.check_route(self.root, log, quality.SMALL)
        (self.root/"parking.png").unlink()
        with self.assertRaisesRegex(ValueError, "missing"):
            quality.check_route(self.root, log, quality.SMALL)

    def test_gates(self):
        frame = dict(name="portraitF.png", matched=False, firstChange={"x": 1},
                     difference=dict(rgbMAE=0, blockSSIM=1, centerMAE=0))
        self.assertFalse(quality.regressions([frame]))
        self.assertTrue(quality.regressions([frame], exact=True))
        for name, value in (("centerMAE", .021), ("rgbMAE", .011), ("blockSSIM", .969)):
            with patch.dict(frame["difference"], {name: value}):
                self.assertTrue(quality.regressions([frame]))
        self.assertFalse(quality.temporal_failures([frame]))
        for name, value in (("rgbMAE", .036), ("blockSSIM", .849), ("temporalResidualMAE", .046)):
            with patch.dict(frame["difference"], {name: value}):
                self.assertTrue(quality.temporal_failures([frame]))

    def test_photo_provenance(self):
        packet = {}
        manifest = self.root/"references.json"
        for view in quality.PHOTO_VIEWS:
            path = self.root/(view+".png")
            path.write_text(view)
            packet[view] = dict(kind="registered photograph", rights="synthetic test only",
                                alignment="fixture", source="test", sha256=quality.digest(path, 100))
        manifest.write_text(json.dumps(packet))
        with patch.object(quality, "compare", return_value=[{"matched": True}]):
            with self.assertRaisesRegex(ValueError, "render reused"):
                quality.photos(None, self.root, self.root, quality.UHD)
        packet["garden"]["rights"] = ""
        manifest.write_text(json.dumps(packet))
        with self.assertRaisesRegex(ValueError, "provenance"):
            quality.photos(None, self.root, self.root, quality.UHD)

    def test_independent_baseline(self):
        output = self.root/"out"
        repo = self.root/"repo"
        with self.assertRaisesRegex(ValueError, "existing independent"):
            quality.check_paths(repo, output, output/"current")
        with self.assertRaisesRegex(ValueError, "outside"):
            quality.check_paths(repo, repo/"out", None)
        quality.check_paths(repo, output, self.root)

    def test_wrong_build(self):
        result = {"source": {"commit": "other"}, "target": {}}
        with patch("subprocess.run") as run:
            run.return_value.returncode = 0
            run.return_value.stdout = json.dumps(result)
            with self.assertRaisesRegex(ValueError, "source"):
                quality.physical_report(self.root, self.root, "expected", "binary")


if __name__ == "__main__":
    unittest.main()
