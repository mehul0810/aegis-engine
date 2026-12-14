import argparse
import os
from pathlib import Path
import runpy
import tempfile
import unittest

verify = runpy.run_path(str(Path(__file__).with_name("verify-static-exports.py")))["verify"]


class VerificationTests(unittest.TestCase):
    def test_separate_matching_files_only(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            recipe = root / "recipe"
            recipe.write_bytes(b"original")
            args = argparse.Namespace(revision="a" * 40, tool="v1", recipe=recipe,
                                      pack=["object.mesh.json"], reference=root / "ref",
                                      first=root / "first", second=root / "second")
            for directory in (args.reference, args.first, args.second):
                directory.mkdir()
                (directory / args.pack[0]).write_text('{"version":5}')
            self.assertEqual(len(verify(args)["outputs"]), 1)
            args.second = args.first
            with self.assertRaises(ValueError):
                verify(args)
            args.second = root / "second"
            (args.second / args.pack[0]).write_text('{"version":4}')
            with self.assertRaises(ValueError):
                verify(args)
            for directory in (args.reference, args.first, args.second):
                (directory / args.pack[0]).write_text('{"version":5}')
                (directory / "extra.mesh.json").write_text('{"version":5}')
            args.pack.append("extra.mesh.json")
            self.assertEqual(len(verify(args)["outputs"]), 2)
            pack = args.second / args.pack[0]
            pack.unlink()
            os.link(args.first / args.pack[0], pack)
            with self.assertRaises(ValueError):
                verify(args)
            pack.unlink()
            pack.symlink_to(args.reference / args.pack[0])
            with self.assertRaises(OSError):
                verify(args)
            pack.unlink()
            pack.write_bytes(b"x" * (4 * 1024 * 1024 + 1))
            with self.assertRaises(ValueError):
                verify(args)
            args.pack = ["../object.mesh.json"]
            with self.assertRaises(ValueError):
                verify(args)


if __name__ == "__main__":
    unittest.main()
