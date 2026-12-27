#!/usr/bin/env python3
"""Exercise the local lookup at a real arm64 release boundary without crashing a process."""

import hashlib
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import unittest

TOOL = Path(__file__).with_name("symbolicate-native-fault.py")


class LookupTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.image = Path(sys.argv[1]).resolve(strict=True)
        uuid_line = subprocess.check_output(["/usr/bin/xcrun", "dwarfdump", "--uuid", cls.image],
                                            text=True, timeout=10)
        cls.uuid = uuid_line.split()[1]
        layout = subprocess.check_output(["/usr/bin/xcrun", "otool", "-l", cls.image], text=True, timeout=10)
        # Independent of the VM-address calculation in the tool. For this
        # executable the __TEXT segment begins at file offset zero.
        section = layout.split("sectname __text\n", 1)[1].split("\nSection", 1)[0]
        cls.first = int(re.search(r"\boffset (\d+)", section)[1])
        cls.end = cls.first + int(re.search(r"\bsize (0x\w+)", section)[1], 16)

    def invoke(self, *offsets, image=None, uuid=None, show=False):
        args = [sys.executable, "-B", TOOL]
        if show:
            args.append("--show-local-symbols")
        return subprocess.run([*args, image or self.image, uuid or self.uuid, *offsets],
                              text=True, capture_output=True, timeout=45)

    def testActualSymbolsInOrderAreRedactedByDefault(self):
        values = [self.first, self.first + 4, self.first]
        args = list(map(hex, values))
        original = self.invoke(*args)
        self.assertEqual(original.returncode, 0, original.stderr)
        self.assertEqual(original.stderr, "")
        report = json.loads(original.stdout)
        self.assertEqual(set(report), {"schemaVersion", "kind", "architecture", "imageUUID", "frames"})
        self.assertEqual(report["kind"], "localSymbolLookup")
        self.assertEqual(report["imageUUID"], self.uuid.lower())
        self.assertEqual(report["architecture"], "arm64")
        local = self.invoke(*args, uuid=self.uuid.lower(), show=True)
        self.assertEqual(local.returncode, 0)
        self.assertEqual(original.stdout, local.stdout)
        self.assertNotIn(str(self.image), local.stderr)
        symbols = local.stderr.splitlines()
        self.assertEqual(len(symbols), len(values))
        self.assertEqual(symbols[0], "main")
        self.assertNotIn("main", original.stdout)
        self.assertEqual(report["frames"], [{"imageOffset": offset,
                         "symbolSha256": hashlib.sha256(name.encode()).hexdigest()}
                         for offset, name in zip(values, symbols)])

    def testBadRequestsDoNotPublishPartialResults(self):
        good = hex(self.first)
        wrong = ("0" if self.uuid[0] != "0" else "1") + self.uuid[1:]
        for invalid in (self.invoke(good, uuid=wrong), self.invoke(good, uuid=".*"),
                        self.invoke(good, "-1"), self.invoke(good, "0x0"),
                        self.invoke(good, hex(self.first + 1)), self.invoke(good, hex(self.end)),
                        self.invoke(good, "0xffffffffffffffff"), self.invoke(*([good] * 33))):
            self.assertGreater(invalid.returncode, 0)
            self.assertEqual(invalid.stdout, "")
            self.assertNotIn(self.uuid, invalid.stderr)
            self.assertNotIn(self.image.name, invalid.stderr)

    def testMissingAndMismatchedDebugSymbols(self):
        with tempfile.TemporaryDirectory() as directory:
            image = Path(directory) / self.image.name
            shutil.copyfile(self.image, image)
            path = Path(str(image) + ".dSYM") / "Contents/Resources/DWARF" / image.name
            path.parent.mkdir(parents=True)
            other = self.image.with_name("aegis-benchmark.dSYM") / "Contents/Resources/DWARF/aegis-benchmark"
            # A second copy of the executable has a matching UUID and a usable
            # symbol table, but it is not the debug companion.
            for source in (None, other, self.image):
                if source is not None:
                    self.assertTrue(source.is_file())
                    path.unlink(missing_ok=True)
                    path.symlink_to(source)
                refused = self.invoke(hex(self.first), image=image)
                self.assertGreater(refused.returncode, 0)
                self.assertEqual(refused.stdout, "")
                self.assertNotIn(image.name, refused.stderr)
                self.assertNotIn(directory, refused.stderr)


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("Usage: test-symbolicate-native-fault.py RELEASE_PATH/aegis-demo")
    unittest.main(argv=[sys.argv[0]])
