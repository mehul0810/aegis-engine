"""Run two clean Courtyard House replays and write a local review packet."""
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

import courtyard_quality as quality


def capture(demo, directory, *arguments):
    directory.mkdir()
    log = directory / "capture.log"
    with log.open("x") as stream:
        result = subprocess.run([demo, *arguments], env=dict(os.environ, AEGIS_WEATHER_EVIDENCE_DIR=str(directory)),
                                timeout=420, stdout=stream, stderr=subprocess.STDOUT)
    quality.require(result.returncode == 0, f"check {directory.name}/capture.log")
    return log.read_text()


def run(args, reader):
    root = quality.SCRIPTS.parent
    demo = (root / ".build/release/aegis-demo").resolve()
    output = args.output.resolve()
    size = quality.UHD if args.full else quality.SMALL
    binary = quality.digest(demo, 256 << 20)
    revision = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=root, text=True).strip()
    dirty = bool(subprocess.check_output(["git", "status", "--porcelain"], cwd=root))
    assets = quality.check_assets()
    resources = quality.package_pins(demo, root)
    quality.check_paths(root, output, args.baseline)
    output.mkdir()
    if args.baseline:
        baseline = output/"baseline"
        baseline.mkdir()
        for view in quality.VIEWS:
            file = args.baseline/(view+".png")
            pin = quality.digest(file, 32 << 20)
            shutil.copyfile(file, baseline/file.name)
            quality.require(quality.digest(baseline/file.name, 32 << 20) == pin, "baseline changed")
    report = {"schema": 1, "baseRevision": revision, "dirty": dirty, "binarySHA256": binary,
              "outputSize": size, "assets": assets, "packagedFiles": resources, "hardware": quality.hardware(demo, output),
              "limits": quality.LIMITS, "temporalLimits": quality.FX_LIMITS,
              "photos": {"status": "missing"}, "physical": {"profileStatus": "missing"},
              "manualReview": "required", "temporal": [], "baseline": []}
    failures = []
    for name in ("current", "repeat"):
        directory = output/name
        log = capture(demo, directory, "--residential-check", *(["--4k"] if args.full else []))
        report[name] = quality.check_route(directory, log, size)
    current = output/"current"
    report["replay"] = quality.compare(reader, current, output/"repeat", quality.views_for(size), size)
    for side in ("referenceRGBA", "candidateRGBA"):
        quality.distinct({Path(f["name"]).stem: f[side] for f in report["replay"]})
    failures += quality.regressions(report["replay"], exact=True)
    if args.baseline:
        report["baseline"] = quality.compare(reader, baseline, current, quality.VIEWS, size)
        failures += quality.regressions(report["baseline"])
    if args.photos:
        report["photos"] = quality.photos(reader, args.photos, current, size)
    if args.full:
        capture(demo, output/"paired", "--residential-temporal-check", "--paired")
        report["temporal"], issues = quality.temporal(reader, output)
        failures += issues
    if args.bundle:
        quality.require(not dirty, "physical evidence requires a clean checkout")
        report["physical"] = quality.physical_report(args.bundle, args.profile, revision, binary)
        if report["physical"]["profileStatus"] != "qualified":
            failures.append("physical evidence did not qualify")
    quality.require(quality.digest(demo, 256 << 20) == binary, "release binary changed during benchmark")
    quality.require(quality.package_pins(demo, root) == resources, "resources changed during benchmark")
    quality.require(subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=root, text=True).strip() == revision,
                    "revision changed during benchmark")
    if not dirty:
        quality.require(not subprocess.check_output(["git", "status", "--porcelain"], cwd=root),
                        "checkout changed during benchmark")
    report["failures"] = failures
    (output/"report.json").write_text(json.dumps(report, indent=2, sort_keys=True, allow_nan=False)+"\n")
    template = (quality.SCRIPTS/"courtyard-report.html").read_text()
    (output/"index.html").write_text(template.replace("/*REPORT*/", json.dumps(report).replace("<", r"\u003c")))
    print("Offscreen evidence written to", output)
    for issue in failures:
        print("FAILED", issue)
    return int(bool(failures))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path, help="new local directory outside the repository")
    parser.add_argument("--full", action="store_true", help="4K replay plus paired native and MetalFX views")
    parser.add_argument("--baseline", type=Path, help="trusted matching raster PNG directory")
    parser.add_argument("--photos", type=Path, help="local registered photographic references")
    parser.add_argument("--bundle", type=Path, help="optional physical three-run bundle")
    parser.add_argument("--profile", type=Path, help="corresponding frozen physical profile")
    args = parser.parse_args()
    if bool(args.profile) != bool(args.bundle):
        parser.error("supply --bundle and --profile together")
    try:
        with tempfile.TemporaryDirectory() as tmp:
            reader = Path(tmp)/"compare"
            subprocess.run(["swiftc", "-O", quality.SCRIPTS/"compare-route-png.swift", "-o", reader],
                           check=True, timeout=180)
            return run(args, reader)
    except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError) as error:
        print("Incomplete Courtyard evidence:", error, file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
