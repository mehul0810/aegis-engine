"""Exercise original engine-owned Blender architecture through the offline and rendering CLIs."""
import argparse
from hashlib import sha256
import json
import math
from pathlib import Path
import re
import runpy
import subprocess
import sys
import tempfile

SCRIPTS = Path(__file__).resolve().parent
ROOT = SCRIPTS.parent
GENERATOR = SCRIPTS / "generate-blender-architecture.py"
ASSETS = ("street", "shop")
LEVELS = (("full", []), ("reduced", ["--planar-lod"]))


def require(condition, message):
    if not condition:
        raise SystemExit(message)


def execute(*command, timeout=30):
    result = subprocess.run(command, capture_output=True, timeout=timeout)
    if result.returncode:
        sys.stderr.buffer.write(result.stdout[-2048:])
        sys.stderr.buffer.write(result.stderr[-2048:])
        raise SystemExit(f"{command[0]} exited {result.returncode}")
    return result.stdout


def digest(path):
    return sha256(path.read_bytes()).hexdigest()


def author(blender, directory):
    print(execute(blender, "--background", "--factory-startup", "--disable-autoexec",
                  "--python-exit-code", "1", "--python", GENERATOR, "--", directory,
                  timeout=120).decode()[-650:])
    manifest = json.loads((ROOT / "Tests/Fixtures/AssetManifestV1/manifest.v1.json").read_bytes())
    manifest["assets"] = []
    for name in ASSETS:
        src = directory / (name + ".gltf")
        manifest["assets"].append(dict(id=f"architecture.{name}.v1", source=src.name,
                                       sourceSha256=digest(src), provenance=dict(
                                           creator="AEGIS project fixture", origin="original",
                                           description=f"Original engine {name} from generate-blender-architecture.py")))
        for ext in ("blend", "glb", "gltf"):
            artifact = directory / (name + "." + ext)
            print(artifact.name, artifact.stat().st_size, digest(artifact))
    (directory / "manifest.v1.json").write_text(json.dumps(manifest, sort_keys=True) + "\n", encoding="utf-8")


def cook(benchmark, directory):
    source = directory / "sources"
    for level, flags in LEVELS:
        execute(sys.executable, "-B", SCRIPTS / "compile-asset-manifest.py", source / "manifest.v1.json",
                directory / level, "--compiler", benchmark, *flags, timeout=90)
    make_glb = runpy.run_path(str(SCRIPTS / "test-static-gltf-compiler.py"))["make_glb"]
    for name in ASSETS:
        gltf = source / (name + ".gltf")
        # The Blender fixture writer removed exporter-only labels. Build
        # the equivalent bounded GLB from the exact normalized document.
        normalized = directory / (name + ".normalized.glb")
        normalized.write_bytes(make_glb(json.loads(gltf.read_bytes())))
        for label, flags in LEVELS:
            folder = directory / label
            document = folder / (name + ".json")
            document.write_bytes((folder / f"architecture.{name}.v1.mesh.json").read_bytes())
            binary = folder / (name + ".mesh")
            execute(benchmark, "--compile-static-gltf-binary", gltf, binary, *flags)
            for target, suffix in ((document, ""), (binary, "-binary")):
                again = folder / ("glb-" + target.name)
                execute(benchmark, "--compile-static-glb" + suffix, normalized, again, *flags)
                require(digest(again) == digest(target), f"{name} {label} GLB parity failed")
                print(name, label, target.name, target.stat().st_size, digest(target))


def source_ranges(source, cooked, reduced):
    # The authoring recipe uses only opaque scalar metallic/roughness.
    # Derive the expected slots and ranges independently of either cook.
    slots, mapping = [], []
    for material in source["materials"]:
        pbr = material["pbrMetallicRoughness"]
        key = (*pbr["baseColorFactor"][:3], pbr.get("metallicFactor", 1), pbr.get("roughnessFactor", 1))
        if key not in slots:
            slots.append(key)
        mapping.append(slots.index(key))
    require(len(mapping) == 7 and len(slots) == 6, "Expected a repeated enamel assignment")
    for i, (expected, actual) in enumerate(zip(slots, cooked["materials"], strict=True)):
        factors = actual["metallicRoughness"]
        observed = (*actual["linearColor"], factors["metallic"], factors["roughness"])
        require(actual["id"] == i and all(abs(a - b) <= 1e-6 for a, b in zip(observed, expected, strict=True)),
                f"Source material {i} changed")
    start = 0
    for part, draw in zip(source["meshes"][0]["primitives"], cooked["submeshes"], strict=True):
        n = source["accessors"][part["indices"]]["count"]
        require(n > 0 and n % 12 == 0, "Expected complete four-triangle panels")
        count = n // 2 if reduced else n
        require(draw == dict(indexStart=start, indexCount=count, material=mapping[part["material"]]),
                f"Unexpected material or incomplete panel range at {start}")
        start += count
    require(start == len(cooked["indices"]), "Unclaimed geometry")


def check_levels(folder, name):
    a, b = [json.loads((folder / level / (name + ".json")).read_bytes()) for level, _ in LEVELS]
    source = json.loads((folder / "sources" / (name + ".gltf")).read_bytes())
    source_ranges(source, a, False)
    source_ranges(source, b, True)
    require(a["materials"] == b["materials"] and len(a["materials"]) == 6,
            "The two enamel materials should share one stable entry")
    require(len(a["submeshes"]) == len(b["submeshes"]) == 7, "Expected seven authored primitive ranges")
    require([s["material"] for s in a["submeshes"]] == [s["material"] for s in b["submeshes"]],
            "Changing level moved a material")
    require(len(a["indices"]) >= 720 and len(b["indices"]) * 5 <= len(a["indices"]) * 4
            and len(b["vertices"]) < len(a["vertices"]), "Expected at least 20% fewer triangles")
    before, after = [(folder / label / (name + ".mesh")).stat().st_size for label, _ in LEVELS]
    require(after < before, "Sectioned binary did not shrink")
    print(name, "triangles", len(a["indices"]) // 3, len(b["indices"]) // 3,
          "vertices", len(a["vertices"]), len(b["vertices"]), "sectioned bytes", before, after)


def report(benchmark, source, flags):
    # Scope the RSS measurement to one renderer invocation. The authoring
    # process has a different lifetime and allocation profile.
    result = subprocess.run(["/usr/bin/time", "-l", benchmark, "--asset-pipeline-report", source, *flags,
                             "--share-identical-textures", "--share-material-pipelines"],
                            capture_output=True, timeout=30, check=False)
    if result.returncode:
        # The system resource summary on stderr can outlive the benchmark diagnostic.
        sys.stderr.buffer.write(result.stdout[-1024:])
        sys.stderr.buffer.write(result.stderr[-1024:])
        raise SystemExit(f"Asset report for {source.name} exited {result.returncode}")
    row = json.loads(result.stdout)
    sample = re.search(rb"(\d+)\s+maximum resident set size", result.stderr)
    require(sample is not None, "Missing per-process RSS")
    row["childPeakRSS"] = int(sample.group(1))
    print(json.dumps(row, sort_keys=True))
    require(0 < row["childPeakRSS"] < 512 * 1024**2, "Exceeded renderer process budget")
    require(row.get("planarLOD", False) == bool(flags) and row["materials"] == 6, "Unexpected registration")
    require(0 < sum(row["registeredMeshSetup"].values()) < 500, "Registration budget exceeded")
    for field, cap in [("compileV5", 500), ("decodeV5", 200), ("decodeBinary", 33.34),
                       ("previewCPUEncode", 33.34), ("previewGPUCommand", 33.34)]:
        require(row[field]["samples"] == 12 and 0 < row[field]["p95MS"] < cap, f"Missed {field} budget")
    return row


def views(command, directory, level, name, clear=False):
    target = directory / ("clear" if clear else level)
    folder = directory / level
    template = json.loads((ROOT / "Examples/SceneDocumentConsumer/scene-v1.json").read_bytes())
    view, instance = template["views"][0], template["instances"][0]
    view["worldOriginMeters"] = [0, 0, 0]
    view["directionalLight"].update(directionTowardLight=[-0.36, 0.48, 0.8], intensity=4)
    instance["positionMeters"] = [80 if clear else 0, 0, 0]
    manifest = folder / f"{name}.assets.json"
    if not clear:
        manifest.write_text(json.dumps(dict(schemaVersion=1, assets=[
            dict(meshIdentifier=9, path=f"{name}.mesh")])), encoding="utf-8")
    cameras = ([([0, 1.7, 8.25], 0.0), ([-3.25, 1.55, 4.5], -0.28)] if name == "street" else
               [([0, 1.55, 2.7], 0.0), ([1.75, 1.45, 1.5], 0.41)])
    for i, (position, yaw) in enumerate(cameras):
        view["camera"].update(positionMeters=position, orientationXYZW=[0, math.sin(yaw/2), 0, math.cos(yaw/2)])
        scene = target / f"{name}-{i}.scene.json"
        scene.write_text(json.dumps(template), encoding="utf-8")
        image = execute(command, "preview-v1", scene, "--assets", manifest, "--view", "1", "640", "360")
        (target / f"{name}-{i}.png").write_bytes(image)


def compare(a, b, mode):
    names = [f"{name}-{i}.png" for name in ASSETS for i in range(2)]
    result = json.loads(execute("swift", SCRIPTS / "compare-route-png.swift", mode,
                                "640", "360", a, b, *names, timeout=90))
    print(json.dumps(result, sort_keys=True))
    require([r["name"] for r in result["frames"]] == names, "Unexpected camera set")
    return result["frames"]


def exercise(blender, products, output):
    require(sys.platform == "darwin", "macOS and Metal are required")
    tools = execute(blender, "--version").decode().splitlines()
    version = tools[0]
    require(version.startswith("Blender 5.3."), f"Unsupported export version {version}")
    print(next(line.strip() for line in tools if "build hash:" in line), digest(blender))
    benchmark = products / "aegis-benchmark"
    scene = products / "aegis-scene"
    print(version)
    for item in (GENERATOR, SCRIPTS / "generate-blender-storefront.py", Path(__file__), benchmark, scene):
        print(item.name, digest(item))
    first, second = output / "one", output / "two"
    for folder in (first, second):
        folder.mkdir()
        (folder / "clear").mkdir()
        author(blender, folder / "sources")
        cook(benchmark, folder)
        for name in ASSETS:
            check_levels(folder, name)
    for pattern in ("sources/*.glb", "sources/*.gltf", "sources/*.json", "*.normalized.glb",
                    "full/*.json", "full/*.mesh", "reduced/*.json", "reduced/*.mesh"):
        a, b = [sorted(p.relative_to(d) for p in d.glob(pattern)) for d in (first, second)]
        require(a and a == b and all(digest(first / p) == digest(second / p) for p in a),
                f"Clean outputs differ for {pattern}")
    results = {}
    for folder in (first, second):
        for name in ASSETS:
            for level, flags in (LEVELS if folder == first else LEVELS[::-1]):
                row = report(benchmark, folder / "sources" / f"{name}.gltf", flags)
                doc = (folder / level / (name + ".json")).read_bytes()
                mesh = json.loads(doc)
                require((row["vertices"], row["triangles"], row["jsonBytes"]) ==
                        (len(mesh["vertices"]), len(mesh["indices"]) // 3, len(doc)),
                        "Renderer report and offline pack disagree")
                key = (name, level)
                identity = tuple(row[field] for field in ("vertices", "triangles", "previewSHA256", "orbitSHA256"))
                require(identity == results.setdefault(key, identity), "Repeat rendering changed")
                views(scene, folder, level, name)
            if folder == first:
                views(scene, folder, "full", name, clear=True)
    for level, _ in LEVELS:
        compare(first / level, second / level, "--replay")
        for row in compare(first / "clear", first / level, "--quality"):
            # One changed pixel contributes at most 1 to the sum.
            require(row["difference"]["rgbMAE"] * 640 * 360 >= 500, "Camera did not see enough of the asset")
    for row in compare(first / "full", first / "reduced", "--quality"):
        mae = row["difference"]["rgbMAE"]
        # One channel changing by > 8 contributes at least 9 units. This
        # conservative bound needs no second PNG decoder.
        require(mae <= 0.002 and mae * 765 / 9 <= 0.005, "Full and reduced levels differ beyond the image budget")
    print("Two original Blender scenes rebuilt, reloaded and compared at both levels and four cameras.")


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("blender", type=Path)
    parser.add_argument("products", type=Path)
    parser.add_argument("--output", type=Path, help="optional new private directory for sources, packs and PNGs")
    args = parser.parse_args()
    tools = args.blender.resolve(strict=True), args.products.resolve(strict=True)
    if args.output:
        args.output.mkdir(mode=0o700)
        exercise(*tools, args.output.resolve(strict=True))
    else:
        with tempfile.TemporaryDirectory(prefix="aegis-architecture-") as directory:
            exercise(*tools, Path(directory))


if __name__ == "__main__":
    main()
