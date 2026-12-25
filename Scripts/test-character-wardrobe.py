"""Check wardrobe geometry gates, optionally including a locally cooked directory."""
from copy import deepcopy
import hashlib
import json
from pathlib import Path
import runpy
import struct
import sys
import unittest

checks = runpy.run_path(str(Path(__file__).with_name("character-wardrobe.py")))
directory = Path(sys.argv[1]) if __name__ == '__main__' and len(sys.argv) == 2 else None


class WardrobeTests(unittest.TestCase):
    def test_only_the_outfit_changes(self):
        preset = tuple(range(12))
        first, second = checks['pair']('F00', preset)
        self.assertEqual(first, ('F00', preset))
        self.assertEqual(second, ('F00-alt', preset[:8]+('02',)+preset[9:]))
        with self.assertRaises(ValueError):
            checks['pair']('F00', second[1])
        with self.assertRaises(ValueError):
            checks['pair']('../M00', preset)

    def test_rejects_identity_change_or_cosmetic_swap(self):
        a = dict(actor='M00', landmarksCM={'neck': [1, 2, 3]},
                 fit=dict(garmentPositionSHA256='a', silhouetteCM=[1, 2]*8))
        b = deepcopy(a)
        validate = checks['validate_pair']
        with self.assertRaises(ValueError):
            validate(a, b)
        b['fit']['garmentPositionSHA256'] = 'b'
        b['fit']['silhouetteCM'][0] += .1
        with self.assertRaises(ValueError):
            validate(a, b)
        b['fit']['silhouetteCM'][0] += .2
        validate(a, b)
        b['landmarksCM']['neck'][0] += .01
        with self.assertRaises(ValueError):
            validate(a, b)

    def test_rejects_missing_or_one_sided_torso(self):
        points = [(x, y, z) for y in (48, 58, 68, 78) for x,z in [(-10,-8), (10,8)]]
        self.assertEqual(len(checks['envelope'](points, 100)), 16)
        for subset in (points[2:], points[::2]):
            with self.assertRaises(ValueError):
                checks['envelope'](subset, 100)

    def test_rejects_crossing_outside_openings(self):
        rig = [(0, 150, 0)] * 27
        rig[8], rig[9], rig[10] = (20, 145, 0), (35, 125, 0), (50, 110, 0)
        classify = checks['classify']
        self.assertEqual(classify((0, 147, 4), rig, True), 'neck')
        self.assertEqual(classify((26, 133, 1), rig, True), 'sleeve')
        self.assertEqual(classify((50, 110, 1), rig, False), 'sleeve')
        for point in [(0, 120, 4), (0, 60, 3), (float('nan'), 150, 0)]:
            with self.assertRaises(ValueError):
                classify(point, rig, True)

    def test_bounds_before_decoding_mesh(self):
        def part(i, count=3, last=2, x=0):
            return (struct.pack('<3I', i, count, 3) + struct.pack('<f48x', x)*3
                    + struct.pack('<3H', 0, 1, last))
        good = [part(i) for i in range(7)]
        read = checks['surfaces']
        self.assertEqual(len(read(good)), 7)
        for invalid in [part(7), part(0, 4097), part(0, last=3), part(0, x=float('inf')),
                        part(0)[:-1], part(1)]:
            with self.assertRaises(ValueError):
                read([invalid]+good[1:])

    @unittest.skipUnless(directory, 'Pass a cooked --wardrobe directory to verify six files')
    def test_cooked_catalog(self):
        seams = runpy.run_path(str(Path(__file__).with_name('test-character-lab.py')))['check_skin_seams']
        manifest = directory/'catalog.json'
        self.assertLessEqual(manifest.stat().st_size, 1 << 20)
        catalog = json.loads(manifest.read_text())
        self.assertEqual(set(catalog), {a+b for a in ('M00','F00','M01') for b in ('','-alt')})
        self.assertEqual(len({entry['sha256'] for entry in catalog.values()}), 6)
        rigs = {}
        formats = set()
        for name,entry in catalog.items():
            code = name[:3]
            path = directory/(name+'.acl')
            self.assertLessEqual(path.stat().st_size, 32 << 20)
            data = path.read_bytes()
            formats.add(data[:4])
            self.assertIn(data[:4], (b'ACL2', b'ACL3'))
            self.assertEqual(data[4:7], code.encode())
            self.assertEqual(hashlib.sha256(data).hexdigest(), entry['sha256'])
            self.assertEqual(hashlib.sha256(data[:-32]).digest(), data[-32:])
            self.assertEqual(entry['actor'], code)
            correction = entry['fit']['correction']
            self.assertGreater(correction['initialTrianglePairs'], 0)
            self.assertEqual(correction['remainingTrianglePairs'], 0)
            self.assertLessEqual(correction['passes'], 10)
            self.assertLessEqual(correction['maxShiftCM'], 1.4)
            self.assertGreaterEqual(correction['minimumNormalDot'], .85)
            self.assertGreaterEqual(correction['edgeRatio'][0], .75)
            self.assertLessEqual(correction['edgeRatio'][1], 1.35)
            for surface in ('skin', 'fabric'):
                contact = entry['fit']['bindContacts'][surface]
                self.assertGreater(contact['edges'], 0)
                self.assertEqual(contact['crossingEdges'], dict(neck=0, sleeve=0))
            self.assertEqual(data[8:336], rigs.setdefault(code, data[8:336]))
            seams(path)
        self.assertEqual(len(formats), 1)
        self.assertEqual(len(set(rigs.values())), 3)
        for actor in rigs:
            checks['validate_pair'](catalog[actor], catalog[actor+'-alt'])


if __name__ == '__main__':
    if len(sys.argv) > 2:
        raise SystemExit('Usage: test-character-wardrobe.py [directory]')
    unittest.main(argv=sys.argv[:1])
