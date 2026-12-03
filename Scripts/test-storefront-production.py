#!/usr/bin/env python3
"""Compare two cooked storefront revisions through the native offscreen route."""
from __future__ import annotations

import argparse
import hashlib
import json
import re
import subprocess
from pathlib import Path

FIELDS = (
    ("firstCellSHA", "firstCellControlSHA", "firstCellIsolatedSHA", "firstCellUnrelatedSHA", "firstCellChangedPixels"),
    ("goalCellSHA", "goalCellControlSHA", "goalCellIsolatedSHA", "goalCellUnrelatedSHA", "goalPackChangedPixels"),
)
SHA256 = re.compile(r"[0-9a-f]{64}")
TIMEOUT = 120
MAX_PACK_BYTES = 768 * 1024


def pack_sha256(pack: Path) -> str:
    if not pack.is_file() or not 0 < pack.stat().st_size <= MAX_PACK_BYTES:
        raise ValueError("Expected a bounded regular storefront pack")
    with pack.open("rb") as source:
        data = source.read(MAX_PACK_BYTES + 1)
    if not 0 < len(data) <= MAX_PACK_BYTES:
        raise ValueError("Storefront pack exceeded its size budget during read")
    return hashlib.sha256(data).hexdigest()


def run(demo: Path, pack: Path, *, missing: bool = False) -> dict:
    result = subprocess.run(
        [str(demo), "--streamed-sector-route-report", "--two-cell-storefront", str(pack)],
        timeout=TIMEOUT, capture_output=True, text=True, check=False,
    )
    if missing:
        if result.returncode == 0 or "Invalid goal sector pack" not in result.stderr:
            raise ValueError("Missing storefront was not rejected by native pack validation")
        return {}
    if result.returncode:
        raise RuntimeError(f"Native storefront run failed ({result.returncode}): {result.stderr[-2500:]}")
    return json.loads(result.stdout)


def compare(original: dict, changed: dict) -> None:
    for key in ("schemaVersion", "width", "height", "device", "cycles", "budgetBytes"):
        if original[key] != changed[key]:
            raise ValueError(f"Native workload changed: {key}")
    for report in (original, changed):
        if not report["resetRestoresPixels"] or report["cycles"] != 8:
            raise ValueError("Expected eight successful identical reset cycles")
        if not 0 < report["peakLogicalMeshBytes"] <= report["budgetBytes"]:
            raise ValueError("Logical mesh residency exceeded the declared bound")
    for image, control, isolated, unrelated, pixel_count in FIELDS:
        for report in (original, changed):
            if not all(SHA256.fullmatch(report[key]) for key in (image, control, isolated, unrelated)):
                raise ValueError(f"Missing native pixel digests: {image}")
            if report[image] == report[control] or not 100 < report[pixel_count] <= report["width"] * report["height"]:
                raise ValueError(f"Storefront draw not isolated: {image}")
        if original[isolated] == changed[isolated]:
            raise ValueError(f"Rebuilt storefront did not change native pixels: {isolated}")
        if original[unrelated] != changed[unrelated]:
            raise ValueError(f"The matched control changed: {unrelated}")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("demo", type=Path, help="absolute aegis-demo executable")
    parser.add_argument("original", type=Path)
    parser.add_argument("changed", type=Path)
    parser.add_argument("report", type=Path, help="new JSON output file")
    args = parser.parse_args()
    demo, original, changed = (p.resolve(strict=True) for p in (args.demo, args.original, args.changed))
    if args.report.exists() or args.report.is_symlink():
        raise ValueError("Report must be a new output path")
    digests = [pack_sha256(pack) for pack in (original, changed)]
    if len(set(digests)) != 2:
        raise ValueError("Cooked original and changed artifacts must differ")
    first, second = run(demo, original), run(demo, changed)
    compare(first, second)
    if digests != [pack_sha256(pack) for pack in (original, changed)]:
        raise ValueError("A storefront revision changed during the route")
    missing = args.report.with_suffix(".intentionally-missing.mesh").absolute()
    if missing.exists() or missing.is_symlink():
        raise ValueError("Missing-pack control must not exist")
    run(demo, missing, missing=True)
    with args.report.open("x", encoding="utf-8") as output:
        json.dump({
            "schemaVersion": 1,
            "originalPackSHA256": digests[0], "changedPackSHA256": digests[1],
            "changedAtBothPlacements": True, "controlViewsUnchanged": True, "missingPackRejected": True,
            "original": first, "changed": second,
        }, output, indent=2)
        output.write("\n")
    print("Two-cell native storefront: both views changed; controls and reset passed; missing pack rejected")


if __name__ == "__main__":
    main()
