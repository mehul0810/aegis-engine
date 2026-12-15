#!/usr/bin/env python3
"""Three paired offscreen runs. Report Metal command duration and CPU submit only."""
import argparse
from decimal import Decimal
import hashlib
import json
from pathlib import Path
import platform
import re
import statistics
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
LIMIT = 64 * 1024
BAND = Decimal("0.10")
HASH = r"[0-9a-f]{64}"
NUMBER = r"([0-9]{1,6}(?:\.[0-9]{1,24})?(?:[eE][+-]?[0-9]{1,2})?)"
TIMING = re.compile(
    rf"(lightCulling|scene)=([a-z]+) lights=([0-9]+) warmup=5 samples=30"
    rf" cpu_ms_p50={NUMBER} p95={NUMBER} p99={NUMBER} gpu_ms_p50={NUMBER} p95={NUMBER} p99={NUMBER}")
ORDER = ["lightCulling:off:32", "lightCulling:on:32", "scene:dry:0", "scene:point:1",
         "scene:point:8", "scene:point:32", "scene:spot:1", "scene:storm:8"]


def parse(raw):
    if len(raw) > LIMIT:
        raise ValueError("benchmark output exceeds 64 KiB")
    lines = raw.decode().splitlines()
    if len(lines) != 5 + len(ORDER):
        raise ValueError("missing or duplicate benchmark sections")
    header = re.fullmatch(r"Scene environment synthetic offscreen reference device=(.{1,128}) "
                          r"extent=320x180 targets=([1-9]\d{0,9}) renderer=([1-9]\d{0,9})", lines[0])
    if not header:
        raise ValueError("expected a 320x180 scene environment report")
    device, targets, renderer = header.groups()
    if lines[-1] != (f"Target ledger peak={targets} final=0; synthetic timings do not establish "
                     "presented cadence or production performance."):
        raise ValueError("target ledger does not match the admitted workload or failed to drain")
    controls = re.fullmatch("Pixel controls" + "".join(
        f" {name}=({HASH})" for name in ("dry", "point", "spot", "wet", "storm", "interior", "point32")), lines[1])
    if not controls or len(set(controls.groups())) != 6 or controls[1] != controls[6]:
        raise ValueError("invalid scene readback controls")
    if not re.fullmatch("Moving weather checkpoints=" + ",".join([HASH] * 5)
                        + " indoorRain=0 cutReset=passed repeatReadback=exact", lines[2]):
        raise ValueError("invalid weather controls")
    if not re.fullmatch(f"Light culling readback={HASH} selected=32/8 byteIdentical=true", lines[3]):
        raise ValueError("culling changed the reference pixels")
    rows = {}
    for key, line in zip(ORDER, lines[4:-1]):
        match = TIMING.fullmatch(line)
        if not match or ":".join(match.groups()[:3]) != key:
            raise ValueError(f"expected {key} with five warmups and 30 samples")
        values = [float(n) for n in match.groups()[3:]]
        for a, b, c in (values[:3], values[3:]):
            if not 0 < a <= b <= c <= 30000:
                raise ValueError(f"invalid timing percentiles for {key}")
        rows[key] = {"cpuSubmitMS": values[:3], "gpuCommandMS": values[3:]}
    identity = {"device": device, "targetBytes": int(targets), "rendererLogicalBytes": int(renderer),
                "pixelControls": lines[1:4]}
    return identity, {"logSHA256": hashlib.sha256(raw).hexdigest(), "timings": rows}


def summarize(raw_runs):
    if len(raw_runs) != 3:
        raise ValueError("require exactly three repetitions")
    parsed = [parse(raw) for raw in raw_runs]
    identity = parsed[0][0]
    if any(info != identity for info, _ in parsed):
        raise ValueError("device, resource footprint or readback hashes changed between runs")
    runs = [run for _, run in parsed]
    medians = {}
    for key in ORDER:
        tails = [run["timings"][key]["gpuCommandMS"][1] for run in runs]
        medians[key] = {"medianP95MS": statistics.median(tails), "spreadMS": max(tails) - min(tails)}
    paired = [Decimal(str(run["timings"]["scene:point:32"]["gpuCommandMS"][1]))
              - Decimal(str(run["timings"]["scene:dry:0"]["gpuCommandMS"][1])) for run in runs]
    delta = statistics.median(paired)
    return {"workload": "scene-environment-320x180-v1", "identity": identity, "runs": runs,
            "percentiles": [50, 95, 99], "warmups": 5, "samples": 30, "gpu": medians,
            "control": {"baseline": "scene:dry:0", "addedLoad": "scene:point:32",
                        "pairedDeltasMS": list(map(float, paired)),
                        "bandMS": float(BAND), "gpuDeltaMS": float(delta), "detected": delta > BAND}}


def digest(path):
    result = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            result.update(chunk)
    return result.hexdigest()


def capture(binary):
    with tempfile.TemporaryFile() as output:
        subprocess.run([str(binary), "--scene-environment-check"], stdout=output, timeout=30, check=True)
        output.seek(0)
        return output.read(LIMIT + 1)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("benchmark", type=Path)
    parser.add_argument("--engine-revision", required=True)
    args = parser.parse_args()
    binary = args.benchmark.resolve()

    def check_revision():
        rev = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=ROOT, text=True, timeout=10).strip()
        if not re.fullmatch("[0-9a-f]{40}", rev) or rev != args.engine_revision:
            raise ValueError("engine revision must match the full checkout HEAD")

    try:
        check_revision()
        before = digest(binary)
        report = summarize([capture(binary) for _ in range(3)])
        if before != digest(binary):
            raise ValueError("benchmark binary changed during capture")
        check_revision()
    except (ValueError, OSError, subprocess.SubprocessError) as error:
        print(f"Profile rejected: {error}", file=sys.stderr)
        return 2
    report.update(checkoutRevision=args.engine_revision, benchmarkSHA256=before, host=platform.platform())
    print(json.dumps(report, sort_keys=True, allow_nan=False))
    if not report["control"]["detected"]:
        print("Added load not detected. Inspect the three raw p95 pairs and spread.", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
