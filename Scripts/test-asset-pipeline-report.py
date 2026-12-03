"""Run a matched bounded glTF/GLB benchmark on a host with a physical Metal device."""

import json
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile


def check_memory(report):
    memory = report["memory"]
    stages = ("beforeRenderers", "emptyRendererLive", "bothRenderersLive", "afterPreview", "afterRelease")
    if set(memory) != set(stages):
        raise SystemExit(f"Invalid memory stage schema: {memory}")
    for stage in stages:
        sample = memory[stage]
        if (set(sample) != {"processPhysicalFootprintBytes", "metalAllocatedBytes"}
                or type(sample["processPhysicalFootprintBytes"]) is not int
                or sample["processPhysicalFootprintBytes"] <= 0
                or type(sample["metalAllocatedBytes"]) is not int
                or sample["metalAllocatedBytes"] < 0):
            raise SystemExit(f"Invalid {stage} memory sample: {sample}")
    for field, start, end in (
            ("emptyRendererAllocationDeltaBytes", "beforeRenderers", "emptyRendererLive"),
            ("loadedRendererAllocationDeltaBytes", "emptyRendererLive", "bothRenderersLive")):
        if report[field] != memory[end]["metalAllocatedBytes"] - memory[start]["metalAllocatedBytes"]:
            raise SystemExit(f"Invalid {field}: {report}")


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
        check_memory(report)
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
        report = json.loads(result.stdout)
        check_memory(report)
        duplicate_reports.append(report)
    separate, shared = duplicate_reports
    if (separate["textureRequests"], shared["textureRequests"], separate["textureUploads"],
            shared["textureUploads"], separate["logicalTextureUploadedBytes"],
            shared["logicalTextureUploadedBytes"]) != (2, 2, 2, 1, 32, 16):
        raise SystemExit(f"Unexpected shared texture upload counts: {duplicate_reports}")
    if separate["visibleChangedPixels"] != shared["visibleChangedPixels"]:
        raise SystemExit("Texture sharing changed preview coverage")
    reports.extend(duplicate_reports)

    storefront = runpy.run_path(Path(__file__).with_name("generate-storefront-fixture.py"))["generate"]
    source = directory / "storefront.gltf"
    generated = json.dumps(storefront(), separators=(",", ":"))
    if json.dumps(storefront(), separators=(",", ":")) != generated:
        raise SystemExit("Storefront generation is not deterministic")
    source.write_text(generated, encoding="utf-8")
    result = subprocess.run([executable, "--asset-pipeline-report", source], capture_output=True,
                            text=True, check=True, timeout=20)
    report = json.loads(result.stdout)
    check_memory(report)
    if (report["vertices"], report["triangles"], report["materials"]) != (240, 120, 4):
        raise SystemExit(f"Unexpected storefront geometry: {report}")
    if report["visibleChangedPixels"] < 1000 or report["logicalTextureUploadedBytes"] < 131072:
        raise SystemExit(f"Missing storefront render or mapped material evidence: {report}")
    reports.append(report)

    shared_result = subprocess.run([executable, "--asset-pipeline-report", source, "--share-material-pipelines"],
                                   capture_output=True, text=True, check=True, timeout=20)
    pipeline_shared = json.loads(shared_result.stdout)
    requests = (report["pipelineRequests"], pipeline_shared["pipelineRequests"])
    creations = (report["pipelineCreations"], pipeline_shared["pipelineCreations"])
    if (requests != (4, 4) or creations != (4, 2) or not pipeline_shared["shareMaterialPipelines"]
            or pipeline_shared["visibleChangedPixels"] != report["visibleChangedPixels"]
            or pipeline_shared["textureUploads"] != report["textureUploads"]):
        raise SystemExit(f"Unexpected storefront pipeline reuse: {pipeline_shared}")
    reports.append(pipeline_shared)

    charge = report["logicalMeshBytes"]
    if report["logicalMeshBudgetBytes"] != 8 * 1024 * 1024:
        raise SystemExit(f"The default registration budget changed: {report}")
    command = [executable, "--asset-pipeline-report", source, "--share-identical-textures", "--mesh-budget-bytes"]
    exact_fit = subprocess.run([*command, str(charge)], capture_output=True, text=True, check=True, timeout=20)
    fitted = json.loads(exact_fit.stdout)
    if (fitted["logicalMeshBudgetBytes"] != charge or not fitted["shareIdenticalTextures"]
            or fitted["visibleChangedPixels"] != report["visibleChangedPixels"]):
        raise SystemExit(f"Exact budget changed the storefront result: {fitted}")
    for invalid, diagnostic in ((str(charge - 1), "exceeds the requested logical budget"), ("-1", "Usage:")):
        rejected = subprocess.run([*command, invalid], capture_output=True, text=True, timeout=20)
        if rejected.returncode != 1 or not rejected.stdout.startswith("AEGIS benchmark failed:") or diagnostic not in rejected.stdout:
            raise SystemExit(f"Unexpected registered mesh budget rejection: {rejected}")

    for report in reports:
        print(json.dumps(report, sort_keys=True))


def main():
    if len(sys.argv) != 2:
        raise SystemExit("usage: test-asset-pipeline-report.py /path/to/aegis-benchmark")
    with tempfile.TemporaryDirectory() as temporary:
        try:
            check(str(Path(sys.argv[1]).resolve()), Path(temporary))
        except subprocess.CalledProcessError as error:
            sys.stderr.write(error.stdout)
            sys.stderr.write(error.stderr)
            raise


if __name__ == "__main__":
    main()
