#!/usr/bin/env python3
"""Exercise the ADR validator CLI on an isolated, synthetic repository."""

from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

SCRIPT = Path(__file__).with_name("validate-adrs.py").resolve()


class ADRTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        subprocess.run(["git", "init", "-q", str(self.root)], check=True)
        self.adr = self.root / "Documentation/adr"
        self.adr.mkdir(parents=True)
        self.record = self.adr / "0001-first.md"
        self.record.write_text("# ADR 0001: First\n\n## Context\n", encoding="utf-8")
        self.script = self.root / "Scripts" / SCRIPT.name
        self.script.parent.mkdir()
        shutil.copyfile(SCRIPT, self.script)

    def lint(self, status, expected=""):
        result = subprocess.run([sys.executable, str(self.script)], capture_output=True, text=True)
        self.assertEqual(result.returncode, status, result.stderr)
        self.assertIn(expected, result.stderr)

    def test_repository(self):
        subprocess.run([sys.executable, str(SCRIPT)], check=True)

    def test_current_paths(self):
        (self.root / "README.md").write_text(
            "[ADR](Documentation/adr/0001-first.md#context)\n"
            "[web](https://example.org/adr/0002-missing.md)\n"
            "[one]: <Documentation/adr/0001-first.md>\n", encoding="utf-8")
        (self.adr / "0002-next.md").write_text(
            "# ADR 0002 — Next\n[one](0001-first.md)\n", encoding="utf-8")
        self.lint(0)

    def test_missing_section(self):
        for path in ("#missing", "0001-first.md#missing"):
            with self.subTest(path=path):
                self.record.write_text(f"# ADR 0001: First\n[section]({path})", encoding="utf-8")
                self.lint(1, "unknown ADR section")

    def test_literal_link_examples(self):
        (self.root / "README.md").write_text(
            "`[old](Documentation/adr/0001-old.md)`\n"
            "```md\n[old](Documentation/adr/0001-old.md)\n```\n", encoding="utf-8")
        self.lint(0)

    def test_duplicate(self):
        (self.adr / "0001-second.md").write_text("# ADR 0001: Second\n", encoding="utf-8")
        self.lint(1, "duplicate ADR 0001")

    def test_missing_or_mismatched_heading(self):
        for heading in ("# ADR 0002: First", "# First", ""):
            with self.subTest(heading=heading):
                self.record.write_text(heading, encoding="utf-8")
                self.lint(1, "expected first heading with ADR 0001")

    def test_filename(self):
        self.record.rename(self.adr / "1-first.md")
        self.lint(1, "expected Documentation/adr/NNNN-lowercase-slug.md")

    def test_stale_links(self):
        for doc, link in [
            (self.root / "README.md", "[old](Documentation/adr/0001-old.md#decision)"),
            (self.adr / "0002-next.md", "[old](0001-old.md)"),
            (self.root / "Documentation/guide.md", "[old]: ../adr/0001-first.md"),
        ]:
            with self.subTest(link=link):
                doc.write_text("# ADR 0002: Next\n" + link, encoding="utf-8")
                self.lint(1, f"{doc.relative_to(self.root)}:2: unknown ADR path")
                doc.unlink()


if __name__ == "__main__":
    unittest.main()
