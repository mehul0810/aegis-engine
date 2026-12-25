#!/usr/bin/env python3
"""Precompile AEGIS production Forward+ Metal shaders into a verified .metallib + SHA-256 manifest."""

from __future__ import annotations

import argparse
import hashlib
import json
import re
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PRODUCTION_SHADERS = [
    ROOT / "Shaders/Geometry/ProductionForward.metal",
    ROOT / "Shaders/Geometry/ProductionForwardV2.metal",
    ROOT / "Shaders/Compute/CullInstances.metal",
    ROOT / "Shaders/Compute/HiZPyramid.metal",
    ROOT / "Shaders/Compute/BatchedSkinning.metal",
    ROOT / "Shaders/Compute/ScreenSpaceEffects.metal",
    ROOT / "Shaders/PostProcessing/ToneMap.metal",
]


def find_toolchain() -> Path:
    result = subprocess.run(
        ["xcodebuild", "-showComponent", "MetalToolchain"],
        check=True,
        capture_output=True,
        text=True,
    )
    match = re.search(r"^Toolchain Search Path:\s*(.+)$", result.stdout, re.MULTILINE)
    if match is None:
        raise RuntimeError("MetalToolchain not found via xcodebuild")
    bin_dir = Path(match.group(1).strip()) / "Metal.xctoolchain" / "usr" / "bin"
    if not (bin_dir / "metal").is_file() or not (bin_dir / "metallib").is_file():
        raise RuntimeError(f"Missing metal/metallib binaries in {bin_dir}")
    return bin_dir


def sha256_file(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def build_metallib(output_dir: Path, target: str = "air64-apple-macos14.0") -> dict:
    bin_dir = find_toolchain()
    output_dir.mkdir(parents=True, exist_ok=True)
    lib_path = output_dir / "ProductionPipeline.metallib"
    manifest_path = output_dir / "ProductionPipeline.json"

    with tempfile.TemporaryDirectory(prefix="aegis-prod-metallib-") as tmp:
        tmp_dir = Path(tmp)
        cache_dir = tmp_dir / "module-cache"
        cache_dir.mkdir()
        air_files = []
        source_hashes = {}
        for shader in PRODUCTION_SHADERS:
            if not shader.is_file():
                raise FileNotFoundError(shader)
            source_hashes[shader.relative_to(ROOT).as_posix()] = sha256_file(shader)
            air_path = tmp_dir / (shader.stem + ".air")
            cmd = [
                str(bin_dir / "metal"),
                "-target", target,
                f"-fmodules-cache-path={cache_dir}",
                "-fno-fast-math",
                "-c", str(shader),
                "-o", str(air_path),
            ]
            subprocess.run(cmd, check=True)
            air_files.append(str(air_path))

        subprocess.run([str(bin_dir / "metallib"), *air_files, "-o", str(lib_path)], check=True)

    manifest = {
        "schemaVersion": 1,
        "target": target,
        "library": lib_path.name,
        "byteCount": lib_path.stat().st_size,
        "librarySHA256": sha256_file(lib_path),
        "sourcesSHA256": source_hashes,
    }
    manifest_path.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
    return manifest


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, required=True, help="Output directory for ProductionPipeline.metallib and manifest")
    parser.add_argument("--target", default="air64-apple-macos14.0")
    args = parser.parse_args()
    manifest = build_metallib(args.out.resolve(), target=args.target)
    print(f"Built {manifest['library']} ({manifest['byteCount']} bytes, sha256={manifest['librarySHA256'][:16]}...)")


if __name__ == "__main__":
    main()
