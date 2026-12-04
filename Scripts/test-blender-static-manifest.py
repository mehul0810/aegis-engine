#!/usr/bin/env python3
"""Verify one original Blender-exported fixture through the static manifest profile."""

from __future__ import annotations

import base64
import copy
import hashlib
import json
import math
from pathlib import Path
import subprocess
import sys
import tempfile


REPOSITORY = Path(__file__).resolve().parents[1]
FIXTURE = REPOSITORY / "Tests/Fixtures/BlenderStaticV1"
MANIFEST = FIXTURE / "manifest.v1.json"
SOURCE = FIXTURE / "storefront.gltf"
COMPILER_SCRIPT = REPOSITORY / "Scripts/compile-asset-manifest.py"
ASSET_ID = "storefront.blender.synthetic.v1"
OUTPUT_FORMAT = "aegis-static-mesh-json-v5"


def require(condition: bool, message: str) -> None:
    if not condition:
        raise SystemExit(message)


def sha256(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def close(actual: float, expected: float, label: str) -> None:
    require(math.isclose(actual, expected, rel_tol=0, abs_tol=1e-5),
            f"{label}: expected {expected}, got {actual}")


def invoke(manifest: Path, output: Path, compiler: Path) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [sys.executable, str(COMPILER_SCRIPT), str(manifest), str(output), "--compiler", str(compiler)],
        capture_output=True,
        text=True,
        check=False,
        timeout=120,
    )


def main() -> None:
    if len(sys.argv) != 2:
        raise SystemExit("usage: test-blender-static-manifest.py /path/to/aegis-benchmark")
    compiler = Path(sys.argv[1]).resolve(strict=True)
    require(compiler.is_file(), f"compiler is not a file: {compiler}")

    manifest_bytes = MANIFEST.read_bytes()
    manifest = json.loads(manifest_bytes)
    require(manifest["schemaVersion"] == 1 and manifest["profile"] == "aegis-static-gltf-v1",
            "fixture manifest does not select the v1 static glTF profile")
    require(manifest["conventions"]["distanceUnit"] == "meter"
            and manifest["conventions"]["coordinateSystem"] == "right-handed-y-up-z-forward",
            "fixture manifest does not declare the tested meter and axis conventions")
    require(len(manifest["assets"]) == 1 and manifest["assets"][0]["id"] == ASSET_ID,
            "fixture manifest must contain exactly one stable asset identity")
    asset = manifest["assets"][0]
    source_bytes = SOURCE.read_bytes()
    require(asset["source"] == SOURCE.name and asset["sourceSha256"] == sha256(source_bytes),
            "fixture manifest source path or SHA-256 does not match the checked-in export")
    require(asset["provenance"]["origin"] == "original",
            "fixture must be recorded as original content")

    source = json.loads(source_bytes)
    require(source.get("asset", {}).get("version") == "2.0"
            and "Blender I/O" in source.get("asset", {}).get("generator", ""),
            "source must identify a Blender-exported glTF 2.0 JSON file")
    buffers = source.get("buffers", [])
    require(len(buffers) == 1 and buffers[0].get("uri", "").startswith(
        "data:application/octet-stream;base64,"),
        "source must contain one embedded binary buffer and no external resources")
    embedded = base64.b64decode(buffers[0]["uri"].split(",", 1)[1], validate=True)
    require(len(embedded) == buffers[0]["byteLength"], "embedded buffer length does not match glTF metadata")
    require(source.get("scene") == 0 and len(source.get("scenes", [])) == 1
            and len(source.get("nodes", [])) == 1 and len(source.get("meshes", [])) == 1,
            "source must contain one scene, node, and static mesh")
    node = source["nodes"][0]
    require(node.get("mesh") == 0 and all(key not in node for key in
                                            ("matrix", "translation", "rotation", "scale", "children")),
            "source node must reference the mesh without transforms or children")
    primitives = source["meshes"][0].get("primitives", [])
    require(len(primitives) == 3, "synthetic storefront should export three material primitives")
    require(all("TEXCOORD_0" in primitive.get("attributes", {})
                and "COLOR_0" not in primitive.get("attributes", {}) for primitive in primitives),
            "source must carry UV set 0 and omit unsupported vertex colors")

    with tempfile.TemporaryDirectory(prefix="aegis-blender-manifest-") as temporary:
        root = Path(temporary)
        outputs = [root / "clean-a", root / "clean-b"]
        results = [invoke(MANIFEST, output, compiler) for output in outputs]
        for result in results:
            require(result.returncode == 0,
                    f"Blender static fixture failed to compile through manifest: {result.stderr}{result.stdout}")
        names = [sorted(path.name for path in output.iterdir()) for output in outputs]
        require(names[0] == names[1] == ["compiled-manifest.v1.json", f"{ASSET_ID}.mesh.json"],
                "manifest did not publish exactly the stable pack and compiled identity")
        for name in names[0]:
            require((outputs[0] / name).read_bytes() == (outputs[1] / name).read_bytes(),
                    f"clean Blender fixture compiles differ for {name}")

        lock_path = outputs[0] / "compiled-manifest.v1.json"
        lock = json.loads(lock_path.read_bytes())
        require(lock["sourceManifestSha256"] == sha256(manifest_bytes)
                and lock["outputFormat"] == OUTPUT_FORMAT
                and lock["conventions"] == manifest["conventions"],
                "compiled identity does not bind the manifest, format, and conventions")
        require(lock["compiler"]["sha256"] == sha256(compiler.read_bytes()),
                "compiled identity does not bind the selected compiler executable")
        require(len(lock["assets"]) == 1, "compiled identity must contain one asset")
        record = lock["assets"][0]
        pack_path = outputs[0] / f"{ASSET_ID}.mesh.json"
        pack_bytes = pack_path.read_bytes()
        require(record["id"] == ASSET_ID and record["source"] == SOURCE.name
                and record["sourceSha256"] == sha256(source_bytes)
                and record["provenance"] == asset["provenance"]
                and record["pack"] == pack_path.name
                and record["packSha256"] == sha256(pack_bytes)
                and record["packBytes"] == len(pack_bytes),
                "compiled manifest does not provide a reproducible installable asset identity")

        pack = json.loads(pack_bytes)
        require(pack["version"] == 5 and len(pack["materials"]) == 3 and len(pack["submeshes"]) == 3,
                "compiled pack did not preserve the expected V5 multi-material mesh")
        vertices = pack["vertices"]
        require(len(vertices) == 144 and all(len(vertex) == 8 for vertex in vertices),
                "compiled pack did not preserve position, normal, and UV vertex records")
        positions = [vertex[:3] for vertex in vertices]
        bounds = [(min(position[axis] for position in positions),
                   max(position[axis] for position in positions)) for axis in range(3)]
        for actual, expected, label in zip(bounds, [(-3, 3), (0, 3), (-0.16, 0.46)],
                                           ("X bounds", "Y-up bounds", "+Z-forward bounds")):
            close(actual[0], expected[0], f"{label} minimum")
            close(actual[1], expected[1], f"{label} maximum")
        uvs = [(vertex[6], vertex[7]) for vertex in vertices]
        require(all(0 <= u <= 1 and 0 <= v <= 1 for u, v in uvs)
                and len(set(uvs)) > 2,
                "compiled UV set 0 is missing, collapsed, or outside the authored [0, 1] range")

        source_materials = source.get("materials", [])
        require(len(source_materials) == len(pack["materials"]), "material count changed during compilation")
        for index, (source_material, packed_material) in enumerate(zip(
                source_materials, pack["materials"])):
            expected = source_material["pbrMetallicRoughness"]["baseColorFactor"][:3]
            require(packed_material["id"] == index and len(packed_material["linearColor"]) == 3,
                    f"material {index} lost its stable local handle or RGB factor")
            for channel, (actual, expected_value) in enumerate(zip(
                    packed_material["linearColor"], expected)):
                close(actual, expected_value, f"material {index} factor channel {channel}")

        unsupported_root = root / "vertex-color"
        unsupported_root.mkdir()
        unsupported_source = copy.deepcopy(source)
        unsupported_source["meshes"][0]["primitives"][0]["attributes"]["COLOR_0"] = 0
        unsupported_path = unsupported_root / "with-color.gltf"
        unsupported_path.write_text(json.dumps(unsupported_source, sort_keys=True,
                                                separators=(",", ":")), encoding="utf-8")
        unsupported_manifest = copy.deepcopy(manifest)
        unsupported_manifest["assets"][0]["source"] = unsupported_path.name
        unsupported_manifest["assets"][0]["sourceSha256"] = sha256(unsupported_path.read_bytes())
        unsupported_manifest_path = unsupported_root / "manifest.v1.json"
        unsupported_manifest_path.write_text(json.dumps(unsupported_manifest, sort_keys=True, indent=2) + "\n",
                                             encoding="utf-8")
        rejected_output = root / "rejected-vertex-color"
        rejected = invoke(unsupported_manifest_path, rejected_output, compiler)
        diagnostic = rejected.stderr + rejected.stdout
        require(rejected.returncode != 0 and "unsupported" in diagnostic.lower() and ASSET_ID in diagnostic
                and unsupported_path.name in diagnostic and "Traceback" not in diagnostic
                and not rejected_output.exists(),
                "unsupported COLOR_0 input did not fail cleanly with source context")

    print(
        "Blender static manifest v1: glTF 2.0 JSON input; meter/Y-up/Z-forward bounds verified; "
        "UV set 0 and three material factors preserved; COLOR_0 rejected; two clean outputs matched byte-for-byte; "
        f"asset={ASSET_ID}, pack={record['packBytes']} bytes, packSha256={record['packSha256']}."
    )


if __name__ == "__main__":
    main()
