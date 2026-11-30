"""Run a matched bounded glTF/GLB benchmark on a host with a physical Metal device."""

import json
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile


def check(executable, directory):
    fixture = runpy.run_path(Path(__file__).with_name("test-static-gltf-compiler.py"))
    gltf = directory / "fixture.gltf"
    glb = directory / "fixture.glb"
    gltf.write_text(json.dumps(fixture["textured_fixture"]()[0]), encoding="utf-8")
    glb.write_bytes(fixture["make_glb"](fixture["textured_fixture"]()[0]))
    reports = []
    for source in (gltf, glb):
        result = subprocess.run([executable, "--asset-pipeline-report", source], capture_output=True,
                                text=True, check=True, timeout=20)
        report = json.loads(result.stdout)
        if (report["schemaVersion"], report["sourceFormat"], report["vertices"], report["triangles"],
                report["materials"]) != (1, source.suffix[1:], 8, 4, 2):
            raise SystemExit(f"Unexpected fixture report: {report}")
        if not 0 < report["binaryBytes"] < report["jsonBytes"] or report["visibleChangedPixels"] < 100:
            raise SystemExit(f"Missing expected size or render evidence: {report}")
        for phase in ("compileV5", "decodeV5", "decodeBinary", "previewGPUCommand", "previewCPUEncode"):
            timing = report[phase]
            if timing["samples"] != 12 or not 0 <= timing["medianMS"] <= timing["p95MS"]:
                raise SystemExit(f"Invalid {phase} timing: {timing}")
        reports.append(report)
    exact = ("jsonBytes", "binaryBytes", "logicalMeshBytes", "visibleChangedPixels")
    if any(reports[0][field] != reports[1][field] for field in exact):
        raise SystemExit(f"The equivalent containers produced different assets: {reports}")
    for report in reports:
        print(json.dumps(report, sort_keys=True))


def main():
    if len(sys.argv) != 2:
        raise SystemExit("usage: test-asset-pipeline-report.py /path/to/aegis-benchmark")
    with tempfile.TemporaryDirectory() as temporary:
        check(str(Path(sys.argv[1]).resolve()), Path(temporary))


if __name__ == "__main__":
    main()
