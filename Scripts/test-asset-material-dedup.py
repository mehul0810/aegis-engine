#!/usr/bin/env python3
"""Verify deterministic cooked material identity through the v1 manifest path."""

from __future__ import annotations

import base64
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile


REPOSITORY = Path(__file__).resolve().parents[1]
FIXTURE = REPOSITORY / "Tests/Fixtures/AssetMaterialDedupV1"
MANIFEST = FIXTURE / "manifest.v1.json"
SOURCE = FIXTURE / "room-corner.gltf"
COMPILER_SCRIPT = REPOSITORY / "Scripts/compile-asset-manifest.py"
ASSET_ID = "room.corner.material-dedup.synthetic.v1"


def require(condition: bool, message: str) -> None:
    if not condition:
        raise SystemExit(message)


def load_json(path: Path):
    return json.loads(path.read_text(encoding="utf-8"))


def compile_manifest(compiler: Path, output: Path) -> None:
    result = subprocess.run(
        [sys.executable, str(COMPILER_SCRIPT), str(MANIFEST), str(output), "--compiler", str(compiler)],
        capture_output=True,
        text=True,
        check=False,
        timeout=120,
    )
    if result.returncode != 0:
        raise SystemExit(f"material-dedup manifest compile failed:\n{result.stdout}{result.stderr}")


def main() -> None:
    if len(sys.argv) != 2:
        raise SystemExit("usage: test-asset-material-dedup.py /path/to/aegis-benchmark")
    compiler = Path(sys.argv[1]).resolve(strict=True)
    require(compiler.is_file(), f"compiler is not a file: {compiler}")

    manifest_bytes = MANIFEST.read_bytes()
    manifest = json.loads(manifest_bytes)
    require(manifest["schemaVersion"] == 1 and manifest["profile"] == "aegis-static-gltf-v1",
            "fixture manifest does not select the existing v1 static glTF profile")
    require(len(manifest["assets"]) == 1 and manifest["assets"][0]["id"] == ASSET_ID,
            "fixture manifest must contain exactly one stable room identity")
    source_bytes = SOURCE.read_bytes()
    asset = manifest["assets"][0]
    require(asset["source"] == SOURCE.name
            and asset["sourceSha256"] == hashlib.sha256(source_bytes).hexdigest(),
            "fixture manifest source hash does not match the checked-in room glTF")

    source = json.loads(source_bytes)
    primitives = source["meshes"][0]["primitives"]
    materials = source["materials"]
    require([primitive["material"] for primitive in primitives] == [0, 1, 2],
            "room fixture must exercise source material order 0, 1, 2")
    require(len(materials) == 3 and len(source["images"]) == 2 and len(source["textures"]) == 2,
            "room fixture must contain three source materials and two equivalent embedded texture inputs")
    buffer_uri = source["buffers"][0]["uri"]
    prefix = "data:application/octet-stream;base64,"
    require(buffer_uri.startswith(prefix), "room fixture buffer must remain embedded")
    buffer = base64.b64decode(buffer_uri[len(prefix):], validate=True)
    image_bytes = []
    for image in source["images"]:
        view = source["bufferViews"][image["bufferView"]]
        start = view.get("byteOffset", 0)
        image_bytes.append(buffer[start:start + view["byteLength"]])
    require(image_bytes[0] == image_bytes[1], "separate source images must have identical encoded bytes")

    with tempfile.TemporaryDirectory(prefix="aegis-material-dedup-") as temporary:
        root = Path(temporary)
        outputs = [root / "clean-a", root / "clean-b"]
        for output in outputs:
            compile_manifest(compiler, output)

        filenames = sorted(path.name for path in outputs[0].iterdir())
        require(filenames == sorted(path.name for path in outputs[1].iterdir()),
                "clean manifest cooks emitted different file sets")
        require(filenames == ["compiled-manifest.v1.json", f"{ASSET_ID}.mesh.json"],
                "clean manifest cooks emitted an unexpected file set")
        for filename in filenames:
            require((outputs[0] / filename).read_bytes() == (outputs[1] / filename).read_bytes(),
                    f"clean cooks differed byte-for-byte in {filename}")

        pack_path = outputs[0] / f"{ASSET_ID}.mesh.json"
        pack_bytes = pack_path.read_bytes()
        pack = json.loads(pack_bytes)
        lock = load_json(outputs[0] / "compiled-manifest.v1.json")
        entry = lock["assets"][0]
        require(pack["version"] == 5 and len(pack["vertices"]) == 12 and len(pack["indices"]) == 18,
                "room fixture did not compile to the expected V5 geometry")
        require([material["id"] for material in pack["materials"]] == [0, 1],
                "equivalent cooked material entries did not preserve source material table order")
        require([submesh["material"] for submesh in pack["submeshes"]] == [0, 0, 1],
                "submeshes did not retain stable source-to-canonical material mapping")
        require([submesh["indexStart"] for submesh in pack["submeshes"]] == [0, 6, 12]
                and all(submesh["indexCount"] == 6 for submesh in pack["submeshes"]),
                "room submesh index ranges changed unexpectedly")
        require(pack["materials"][0]["baseColor"] == pack["materials"][1]["baseColor"],
                "separate equivalent images did not produce equal cooked texture pixels")
        require(pack["materials"][0]["linearColor"] != pack["materials"][1]["linearColor"],
                "distinct floor material factors were incorrectly merged")
        require(entry["id"] == ASSET_ID and entry["sourceSha256"] == asset["sourceSha256"]
                and entry["packSha256"] == hashlib.sha256(pack_bytes).hexdigest()
                and entry["packBytes"] == len(pack_bytes),
                "compiled manifest did not preserve stable source and pack identity")

        print(
            "Asset material dedup: two clean manifest cooks matched byte-for-byte; "
            f"source SHA-256 {asset['sourceSha256']}; pack {len(pack_bytes)} bytes; "
            f"{len(materials)} source materials -> {len(pack['materials'])} cooked materials; "
            f"submesh map {[submesh['material'] for submesh in pack['submeshes']]}"
        )


if __name__ == "__main__":
    main()
