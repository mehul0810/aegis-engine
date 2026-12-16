import os
import json
from pathlib import Path
import tempfile
import unittest

from cook_landscape import compile_brief, cook, PRESETS


class LandscapeTests(unittest.TestCase):
    def setUp(self):
        self.zone = dict(center=[0, 0], radii=[20, 30], profile="alpine")
        self.doc = dict(version=1, cloud=.6, snowLine=800, zones=[self.zone])

    def test_all_presets_and_custom(self):
        self.doc["zones"] = [dict(self.zone, profile=x) for x in [*PRESETS, [0, 1, 0, .5]]]
        text = compile_brief(json.dumps(self.doc))
        self.assertEqual(text, compile_brief(json.dumps(self.doc, indent=2, sort_keys=True)))
        self.assertNotIn("@", text)
        self.assertEqual(text.count("{float4("), len(self.doc["zones"]))

    def test_invalid(self):
        for delta in [dict(version=True), dict(cloud=float("nan")), dict(zones=[]),
                      dict(zones=[self.zone]*17), dict(snowLine=1e10), dict(extra=1), dict(daylight=None),
                      dict(daylight=dict(pivot=.18, contrast=3, offsetEV=0))]:
            with self.assertRaises(ValueError):
                compile_brief(json.dumps({**self.doc, **delta}))
        for delta in [dict(profile="invalid"), dict(profile=[1, 2, 0, 0]), dict(radii=[0, 2]),
                      dict(center=[1]), dict(center=[False, 1]), dict(center=["0);", 7])]:
            with self.assertRaises(ValueError):
                compile_brief(json.dumps(dict(self.doc, zones=[{**self.zone, **delta}])))
        for raw in [b" "*16385, b'{"cloud":0,"cloud":1}']:
            with self.assertRaises(ValueError):
                compile_brief(raw)

    def test_recovery(self):
        with tempfile.TemporaryDirectory() as root:
            src, dst = Path(root)/"source", Path(root)/"result"
            src.write_text(json.dumps(self.doc))
            cook(src, dst)
            prior = dst.read_bytes()
            alias = Path(root)/"alias"
            os.link(dst, alias)
            for pairs in [[(alias, src)], [(dst, src)], [(src, dst)], [(src, src)]*17]:
                with self.assertRaises(ValueError):
                    cook(src, dst, pairs)
                self.assertEqual(dst.read_bytes(), prior)
            src.write_text("{")
            with self.assertRaises(ValueError):
                cook(src, dst)
            self.assertEqual(dst.read_bytes(), prior)
            src.write_text(json.dumps(dict(self.doc, cloud=.2)))
            cook(src, dst)
            self.assertNotEqual(dst.read_bytes(), prior)


if __name__ == "__main__":
    unittest.main()
