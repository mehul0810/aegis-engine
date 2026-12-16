import json
from pathlib import Path
import tempfile
import unittest
from cook_frontage import bake, cook


class FrontageTests(unittest.TestCase):
    def test_repeat(self):
        raw = b'{"version":1,"seed":4,"modules":{"rail":[[5,[-20,0,0],[10,0,0],[2,3,4],[0,1,2]]]}}'
        self.assertEqual(bake(raw), bake(raw))
        boxes = json.loads(bake(raw))["modules"]["rail"]
        self.assertEqual([b[0] for b in boxes], [-20,-10,0,10,20])
        self.assertGreater(len(set(b[-1] for b in boxes)), 1)
        self.assertNotEqual(boxes, json.loads(bake(raw.replace(b":4,", b":5,")))["modules"]["rail"])
        with tempfile.TemporaryDirectory() as d:
            src, dst = Path(d)/"brief", Path(d)/"boxes"
            src.write_bytes(raw)
            cook(src, dst)
            for bad in [raw*500, raw.replace(b"[5,", b"[true,"), raw.replace(b"[5,", b"[65,"),
                        raw.replace(b"[10,", b"[0,"), raw.replace(b"[10,", b"[64000,"),
                        raw.replace(b"1,2]", b"1,16]"), raw.replace(b"rail", b"../bad")]:
                src.write_bytes(bad)
                with self.assertRaises(ValueError):
                    cook(src, dst)
                self.assertEqual(dst.read_text(), bake(raw))
            src.write_bytes(raw)
            cook(src, dst)
            self.assertEqual(dst.read_text(), bake(raw))


if __name__ == "__main__":
    unittest.main()
