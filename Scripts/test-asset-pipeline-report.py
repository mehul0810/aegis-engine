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
        setup = report["registeredMeshSetup"]
        if set(setup) != {"geometryBuffersMS", "texturesMS", "materialPipelinesMS"}:
            raise SystemExit(f"Invalid registered asset phase schema: {setup}")
        if min(setup.values()) < 0 or sum(setup.values()) > report["loadedRendererStartupMS"]:
            raise SystemExit(f"Asset setup phases do not fit within measured startup: {report}")
        reports.append(report)
    exact = ("jsonBytes", "binaryBytes", "logicalMeshBytes", "visibleChangedPixels")
    if any(reports[0][field] != reports[1][field] for field in exact):
        raise SystemExit(f"The equivalent containers produced different assets: {reports}")
    repeated = fixture["textured_fixture"]()[0]
    material = repeated["materials"][1]["pbrMetallicRoughness"]
    material["baseColorTexture"] = {"index": 0, "texCoord": 0}
    duplicate_source = directory / "duplicate-maps.gltf"
    duplicate_source.write_text(json.dumps(repeated), encoding="utf-8")

    options = ([], ["--share-identical-textures"])
    duplicate_reports = []
    for extra in options:
        result = subprocess.run([executable, "--asset-pipeline-report", duplicate_source, *extra],
                                capture_output=True, text=True, check=True, timeout=20)
        duplicate_reports.append(json.loads(result.stdout))
    separate, shared = duplicate_reports
    if (separate["textureRequests"], shared["textureRequests"], separate["textureUploads"],
            shared["textureUploads"], separate["logicalTextureUploadedBytes"],
            shared["logicalTextureUploadedBytes"]) != (2, 2, 2, 1, 32, 16):
        raise SystemExit(f"Unexpected shared texture upload counts: {duplicate_reports}")
    if separate["visibleChangedPixels"] != shared["visibleChangedPixels"]:
        raise SystemExit("Texture sharing changed preview coverage")
    reports.extend(duplicate_reports)

    for report in reports:
        print(json.dumps(report, sort_keys=True))


def main():
    if len(sys.argv) != 2:
        raise SystemExit("usage: test-asset-pipeline-report.py /path/to/aegis-benchmark")
    with tempfile.TemporaryDirectory() as temporary:
        check(str(Path(sys.argv[1]).resolve()), Path(temporary))


if __name__ == "__main__":
    main()
