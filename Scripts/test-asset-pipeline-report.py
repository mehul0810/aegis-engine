"""Run a matched bounded glTF/GLB benchmark on a host with Metal access."""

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


def check_tiny_asset(executable, source, *, textured):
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
    if (any(type(value) not in (int, float) or not 0 <= value <= sys.float_info.max for value in setup.values())
            or sum(setup.values()) > report["loadedRendererStartupMS"]):
        raise SystemExit(f"Asset setup phases do not fit within measured startup: {report}")
    if setup["geometryBuffersMS"] <= 0 or setup["materialPipelinesMS"] <= 0:
        raise SystemExit(f"Missing registered geometry or material setup: {report}")
    fields = ("textureRequests", "textureUploads", "logicalTextureUploadedBytes")
    expected = (1, 1, 2 * 2 * 4) if textured else (0, 0, 0)
    if (any(type(report.get(field)) is not int for field in fields)
            or tuple(report[field] for field in fields) != expected):
        raise SystemExit(f"Unexpected registered texture counts for {source.name}: {report}")
    if (setup["texturesMS"] > 0) != textured:
        raise SystemExit(f"Registered texture time does not match texture work for {source.name}: {setup}")
    check_memory(report)
    return report


def check(executable, directory):
    fixture = runpy.run_path(Path(__file__).with_name("test-static-gltf-compiler.py"))
    fans = directory / "panels.gltf"
    fans.write_text(json.dumps(fixture["textured_fixture"](planar_fans=True)[0]), encoding="utf-8")
    def report_fans(*flags):
        row = json.loads(subprocess.check_output(
            [executable, "--asset-pipeline-report", fans, *flags], timeout=20))
        check_memory(row)
        return row
    dense = report_fans()
    reduced = report_fans("--planar-lod")
    if ("planarLOD" in dense or reduced.get("planarLOD") is not True
            or (dense["vertices"], dense["triangles"], reduced["vertices"], reduced["triangles"]) != (10, 8, 8, 4)
            or dense["logicalMeshBytes"] <= reduced["logicalMeshBytes"]
            or min(dense["visibleChangedPixels"], reduced["visibleChangedPixels"]) <= 100
            or any(dense[k] != reduced[k] for k in ["materials", "textureRequests", "logicalTextureUploadedBytes"])):
        raise SystemExit("LOD report changed texture ownership or did not reduce the registered mesh")
    again = report_fans("--planar-lod", "--share-identical-textures", "--share-material-pipelines")
    if any(again[k] != reduced[k] for k in ["previewSHA256", "orbitSHA256"]):
        raise SystemExit("A repeated LOD changed its rendering")
    gltf = directory / "fixture.gltf"
    glb = directory / "fixture.glb"
    gltf.write_text(json.dumps(fixture["textured_fixture"]()[0]), encoding="utf-8")
    glb.write_bytes(fixture["make_glb"](fixture["textured_fixture"]()[0]))
    reports = [check_tiny_asset(executable, source, textured=True) for source in (gltf, glb)]
    exact = ("jsonBytes", "binaryBytes", "logicalMeshBytes", "visibleChangedPixels")
    if any(reports[0][field] != reports[1][field] for field in exact):
        raise SystemExit(f"The equivalent containers produced different assets: {reports}")

    untextured = directory / "untextured.gltf"
    untextured.write_text(json.dumps(fixture["fixture"]()), encoding="utf-8")
    untextured_report = check_tiny_asset(executable, untextured, textured=False)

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
    both = subprocess.run([executable, "--asset-pipeline-report", duplicate_source,
                           "--share-identical-textures", "--share-material-pipelines"],
                          capture_output=True, text=True, check=True, timeout=20)
    paired = json.loads(both.stdout)
    check_memory(paired)
    if (paired["textureUploads"] != 1 or paired["pipelineCreations"] != 1
            or paired["pipelineRequests"] != 2 or paired["textureRequests"] != 2
            or any(paired[key] != separate[key] for key in ("previewSHA256", "orbitSHA256"))):
        raise SystemExit(f"Paired sharing did not preserve the two-material render: {paired}")
    reports.extend([*duplicate_reports, paired])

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
    for row in (report, pipeline_shared):
        if (row["pipelineInventoryTruncated"] or len(row["pipelineVariants"]) != 2 or len(row["repeatSceneWallMS"]) != 12
                or not all(t > 0 for t in [row["firstSceneWallMS"], row["firstSceneGPUMS"], *row["repeatSceneWallMS"]])
                or row["previewSHA256"] != report["previewSHA256"]
                or row["orbitSHA256"] != report["orbitSHA256"]
                or any(len(row[k]) != 12 or min(row[k]) <= 0 for k in ("orbitWallMS", "repeatedOrbitWallMS"))):
            raise SystemExit("First and warmed pipeline controls disagree")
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

    # Reuse both resources together at exactly the admitted charge, after refusal.
    combined = subprocess.run([*command[:-1], "--share-material-pipelines", command[-1], str(charge)],
                              capture_output=True, text=True, check=True, timeout=20)
    recovered = json.loads(combined.stdout)
    check_memory(recovered)
    if (not recovered["shareMaterialPipelines"] or not recovered["shareIdenticalTextures"]
            or recovered["pipelineCreations"] != 2 or recovered["pipelineRequests"] != 4
            or recovered["textureUploads"] != fitted["textureUploads"]
            or recovered["logicalMeshBudgetBytes"] != charge
            or any(recovered[k] != report[k] for k in ("previewSHA256", "orbitSHA256", "visibleChangedPixels"))
            or any(not 0 < recovered[k]["p95MS"] < float("inf") for k in ("previewCPUEncode", "previewGPUCommand"))):
        raise SystemExit(f"Combined material sharing changed output or accounting: {recovered}")
    reports.append(recovered)
    for report in reports:
        print(json.dumps(report, sort_keys=True))
    print("Untextured asset timing control passed: " + json.dumps(untextured_report, sort_keys=True))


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
