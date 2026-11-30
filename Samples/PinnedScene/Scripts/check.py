#!/usr/bin/env python3
"""Check the independent sample's headless inspection and argument handling."""

import json
from pathlib import Path
import subprocess
import sys


def main():
    if len(sys.argv) != 2:
        raise SystemExit("usage: check.py /path/to/PinnedScene")
    executable = Path(sys.argv[1]).resolve(strict=True)
    good = subprocess.run([str(executable), "--inspect"], check=True, capture_output=True, text=True, timeout=5)
    report = json.loads(good.stdout)
    expected = {"schemaVersion": 1, "registeredMeshes": 2, "placedMeshes": 2, "logicalMeshBytes": 584}
    if report != expected:
        raise SystemExit(f"Unexpected bundled scene report: {report}")
    bad = subprocess.run([str(executable), "--unknown"], capture_output=True, text=True, timeout=5)
    if bad.returncode == 0 or "Usage: PinnedScene" not in bad.stderr:
        raise SystemExit("Unknown argument did not fail with usage")
    print("Pinned scene inspection and argument checks passed.")


if __name__ == "__main__":
    main()
