#!/usr/bin/env python3
"""Build or check the offline Metal library for the generic scene renderer."""

import argparse
import hashlib
import json
import subprocess
import tempfile
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
SOURCE = Path("Shaders/Geometry/Street.metal")
SOURCE_SHA256 = "e8ffa54e95d6ff1a62bcdfd004b0f04728233a6b37ac1a1d73b4c9d5269d8233"
LIBRARY = "SceneSnapshot.metallib"
MANIFEST = "SceneSnapshot.json"
TARGET = "air64-apple-macos14.0"
LANGUAGE = "metal3.1"
# Include the snapshot material, weather, glass and motion pipelines.
FUNCTIONS = {
    "vertex": ["street_snapshot_vertex", "street_snapshot_vertex_blend", "street_snapshot_vertex_tangent", "street_rain_vertex", "street_glass_vertex", "street_snapshot_motion_vertex"],
    "fragment": [
        "street_snapshot_fragment", "street_snapshot_fragment_hdr", "street_snapshot_fragment_material",
        "street_snapshot_fragment_textured", "street_snapshot_fragment_textured_hdr",
        "street_snapshot_fragment_material_textured", "street_snapshot_fragment_material_mapped", "street_rain_fragment", "street_glass_fragment", "street_snapshot_fragment_shell", "street_snapshot_fragment_diffuse_skin", "street_snapshot_motion_fragment",
        "street_snapshot_receiver_material", "street_snapshot_receiver_textured", "street_snapshot_receiver_mapped",
    ],
}


def read_bounded(path, limit):
    if not path.is_file() or path.is_symlink():
        raise ValueError(f"expected a regular file: {path}")
    with path.open("rb") as stream:
        data = stream.read(limit + 1)
    if not 0 < len(data) <= limit:
        raise ValueError(f"invalid size for {path.name} (limit {limit} bytes)")
    return data


def library_manifest(directory):
    library = read_bounded(directory / LIBRARY, 8 * 1024 * 1024)
    if not library.startswith(b"MTLB"):
        raise ValueError(f"invalid Metal library signature: {LIBRARY}")
    contract = {
        "schemaVersion": 1,
        "shaderABI": 21,
        "metalTarget": TARGET,
        "language": LANGUAGE,
        "sourceSHA256": SOURCE_SHA256,
        "requiredFunctions": FUNCTIONS,
        "library": LIBRARY,
        "byteCount": len(library),
        "librarySHA256": hashlib.sha256(library).hexdigest(),
    }
    return contract


def canonical_bytes(contract):
    return (json.dumps(contract, sort_keys=True, indent=2) + "\n").encode("utf-8")


def verify(directory, expected_digest):
    actual = read_bounded(directory / MANIFEST, 4096)
    contract = library_manifest(directory)
    if contract["librarySHA256"] != expected_digest:
        raise ValueError("library differs from the independently pinned SHA-256")
    if actual != canonical_bytes(contract):
        raise ValueError("manifest mismatch: expected the canonical snapshot ABI and library digest")


def build(destination):
    if destination.exists() or destination.is_symlink():
        raise ValueError(f"output already exists: {destination}")
    source = read_bounded(ROOT / SOURCE, 1024 * 1024)
    if hashlib.sha256(source).hexdigest() != SOURCE_SHA256:
        raise ValueError(f"unreviewed {SOURCE} digest: review the shader ABI before building")
    with tempfile.TemporaryDirectory(dir=destination.parent, prefix=".aegis-metal-") as temp:
        work = Path(temp)
        output = work / "bundle"
        output.mkdir()
        # Compile the exact bytes we checked, with fixed relative input and output names.
        (work / SOURCE.name).write_bytes(source)
        subprocess.run([
            "xcrun", "--sdk", "macosx", "metal", "-target", TARGET, f"-std={LANGUAGE}",
            "-fmodules-cache-path=module-cache", SOURCE.name, "-o", f"bundle/{LIBRARY}",
        ], cwd=work, check=True)
        contract = library_manifest(output)
        (output / MANIFEST).write_bytes(canonical_bytes(contract))
        output.rename(destination)
        print(f"library SHA-256: {contract['librarySHA256']}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("build").add_argument("directory", type=Path)
    check = commands.add_parser("verify")
    check.add_argument("directory", type=Path)
    check.add_argument("--expected-sha256", required=True, help="library digest from the reviewed build")
    check.add_argument("--device-probe", type=Path, help="also run the compiled headless Metal probe")
    args = parser.parse_args()
    try:
        if args.command == "build":
            build(args.directory.absolute())
        else:
            verify(args.directory, args.expected_sha256)
            if args.device_probe:
                symbols = [f"{stage}:{name}" for stage, names in FUNCTIONS.items() for name in names]
                subprocess.run([args.device_probe.resolve(), args.directory / LIBRARY, *symbols], check=True)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"{args.command} failed: {error}\n")
    print(f"{args.command} OK: {args.directory}")


if __name__ == "__main__":
    main()
