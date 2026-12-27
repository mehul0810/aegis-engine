#!/usr/bin/env python3
"""Compile a bounded AEGIS v1 asset manifest with the existing Swift importer."""

from __future__ import annotations

import argparse
import ctypes
import errno
import hashlib
import json
import os
import platform
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import time
from pathlib import Path, PurePosixPath

PHASE_RUNNER_DIRECTORY = Path(__file__).resolve().parents[1] / "Samples/PinnedScene/Scripts"
sys.path.insert(0, str(PHASE_RUNNER_DIRECTORY))
from phase_runner import PhaseError, PhaseFailure, PhaseOutputLimit, PhaseTimeout, run_phase


MAX_MANIFEST_BYTES = 256 * 1024
MAX_SOURCE_BYTES = 24 * 1024 * 1024
MAX_TOTAL_SOURCE_BYTES = 64 * 1024 * 1024
MAX_ASSETS = 32
MAX_TOTAL_OUTPUT_BYTES = 64 * 1024 * 1024
MAX_PACK_BYTES = 768 * 1024
MAX_COMPILER_BYTES = 512 * 1024 * 1024
MAX_COMPILER_DIAGNOSTIC_BYTES = 64 * 1024

PROFILE = "aegis-static-gltf-v1"
OUTPUT_FORMAT = "aegis-static-mesh-json-v5"
CONVENTIONS = {
    "distanceUnit": "meter",
    "coordinateSystem": "right-handed-y-up-z-forward",
    "frontFace": "counter-clockwise",
    "baseColor": "sRGB",
    "metallicRoughness": "linear",
    "normalMap": "linear",
}
SUPPORTED_FEATURES = [
    "gltf-2.0-json",
    "one-scene",
    "one-identity-node",
    "one-static-mesh",
    "indexed-triangle-primitives",
    "embedded-buffer",
    "opaque-metallic-roughness-factors",
    "embedded-base-color-png-jpeg",
    "embedded-metallic-roughness-png",
    "embedded-normal-png-with-authored-tangents",
]
REJECTED_FEATURES = [
    "external-resources",
    "multiple-scenes-or-meshes",
    "non-identity-node-transforms",
    "skins-and-animation",
    "non-triangle-or-unindexed-primitives",
    "transparency",
    "unknown-extensions",
    "unsupported-texture-formats",
]


class ManifestError(Exception):
    pass


def object_without_duplicate_keys(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ManifestError(f"duplicate JSON key {key!r}")
        result[key] = value
    return result


def reject_non_json_constant(value):
    raise ManifestError(f"invalid JSON number {value!r}")


def require_stable_read(descriptor, before, count, label):
    """Reject partial or concurrently edited byte streams before publication."""
    after = os.fstat(descriptor)
    identity = lambda entry: (entry.st_dev, entry.st_ino, entry.st_size,
                              entry.st_mtime_ns, entry.st_ctime_ns)
    if count != before.st_size or identity(before) != identity(after):
        raise ManifestError(f"{label}: file changed while reading")


def read_regular_file(path: Path | str, limit: int, label: str, *, directory_fd=None) -> bytes:
    flags = (os.O_RDONLY | getattr(os, "O_CLOEXEC", 0) | getattr(os, "O_NOFOLLOW", 0)
             | getattr(os, "O_NONBLOCK", 0))
    try:
        descriptor = os.open(path, flags, dir_fd=directory_fd)
    except OSError as error:
        raise ManifestError(f"{label}: cannot open regular file without following a symlink: {error}") from error
    try:
        metadata = os.fstat(descriptor)
        if not stat.S_ISREG(metadata.st_mode):
            raise ManifestError(f"{label}: input must be a regular file")
        if metadata.st_size <= 0 or metadata.st_size > limit:
            raise ManifestError(f"{label}: file size must be between 1 and {limit} bytes")
        chunks = []
        total = 0
        while total <= limit:
            chunk = os.read(descriptor, min(64 * 1024, limit + 1 - total))
            if not chunk:
                break
            chunks.append(chunk)
            total += len(chunk)
        if total > limit:
            raise ManifestError(f"{label}: file exceeds the {limit}-byte limit")
        require_stable_read(descriptor, metadata, total, label)
        return b"".join(chunks)
    finally:
        os.close(descriptor)


def require_object(value, label: str) -> dict:
    if not isinstance(value, dict):
        raise ManifestError(f"{label}: expected an object")
    return value


def require_exact_keys(value: dict, required: set[str], optional: set[str], label: str) -> None:
    missing = required - value.keys()
    extra = value.keys() - required - optional
    if missing:
        raise ManifestError(f"{label}: missing field(s): {', '.join(sorted(missing))}")
    if extra:
        raise ManifestError(f"{label}: unsupported field(s): {', '.join(sorted(extra))}")


def parse_manifest(raw: bytes, path: Path) -> dict:
    try:
        document = json.loads(
            raw.decode("utf-8"),
            object_pairs_hook=object_without_duplicate_keys,
            parse_constant=reject_non_json_constant,
        )
    except (UnicodeDecodeError, json.JSONDecodeError, ManifestError, RecursionError) as error:
        raise ManifestError(f"manifest {path}: invalid UTF-8 JSON: {error}") from error
    pending = [document]
    while pending:
        value = pending.pop()
        if isinstance(value, str):
            try:
                value.encode("utf-8")
            except UnicodeEncodeError as error:
                raise ManifestError(f"manifest {path}: strings must contain valid Unicode scalar values") from error
        elif isinstance(value, dict):
            pending.extend(value.keys())
            pending.extend(value.values())
        elif isinstance(value, list):
            pending.extend(value)
    manifest = require_object(document, "manifest")
    require_exact_keys(
        manifest,
        {"schemaVersion", "profile", "conventions", "features", "outputFormat", "assets"},
        set(),
        "manifest",
    )
    if type(manifest["schemaVersion"]) is not int or manifest["schemaVersion"] != 1:
        raise ManifestError("manifest.schemaVersion: only version 1 is supported")
    if manifest["profile"] != PROFILE:
        raise ManifestError(f"manifest.profile: expected {PROFILE!r}")
    if manifest["outputFormat"] != OUTPUT_FORMAT:
        raise ManifestError(f"manifest.outputFormat: only {OUTPUT_FORMAT!r} is supported")
    if manifest["conventions"] != CONVENTIONS:
        raise ManifestError("manifest.conventions: values must match the v1 unit, coordinate, and color contract")
    features = require_object(manifest["features"], "manifest.features")
    require_exact_keys(features, {"supported", "rejected"}, set(), "manifest.features")
    if features["supported"] != SUPPORTED_FEATURES or features["rejected"] != REJECTED_FEATURES:
        raise ManifestError("manifest.features: lists must match the compiler's explicit v1 supported/rejected profile")
    assets = manifest["assets"]
    if not isinstance(assets, list) or not 1 <= len(assets) <= MAX_ASSETS:
        raise ManifestError(f"manifest.assets: expected 1 to {MAX_ASSETS} entries")

    seen_ids = set()
    seen_sources = set()
    for index, raw_asset in enumerate(assets):
        label = f"manifest.assets[{index}]"
        asset = require_object(raw_asset, label)
        require_exact_keys(asset, {"id", "source", "sourceSha256", "provenance"}, set(), label)
        asset_id = asset["id"]
        if not isinstance(asset_id, str) or re.fullmatch(r"[a-z0-9][a-z0-9._-]{0,63}", asset_id) is None:
            raise ManifestError(f"{label}.id: expected a stable lowercase ID of 1 to 64 safe characters")
        if asset_id in seen_ids:
            raise ManifestError(f"{label}.id: duplicate stable ID {asset_id!r}")
        seen_ids.add(asset_id)

        source = asset["source"]
        if not isinstance(source, str) or "\\" in source or "\x00" in source:
            raise ManifestError(f"{label}.source: expected a repository-relative POSIX path")
        source_parts = source.split("/")
        if source.startswith("/") or any(part in ("", ".", "..") for part in source_parts):
            raise ManifestError(f"{label}.source: absolute paths and dot segments are not allowed")
        relative = PurePosixPath(*source_parts)
        if relative.suffix != ".gltf":
            raise ManifestError(f"{label}.source: v1 accepts only .gltf source files")
        if source in seen_sources:
            raise ManifestError(f"{label}.source: source path is already assigned to another asset")
        seen_sources.add(source)

        digest = asset["sourceSha256"]
        if not isinstance(digest, str) or re.fullmatch(r"[0-9a-f]{64}", digest) is None:
            raise ManifestError(f"{label}.sourceSha256: expected 64 lowercase hexadecimal characters")

        provenance = require_object(asset["provenance"], f"{label}.provenance")
        require_exact_keys(provenance, {"origin", "creator", "description"}, {"license"},
                           f"{label}.provenance")
        origin = provenance["origin"]
        if not isinstance(origin, str) or origin not in ("original", "third_party"):
            raise ManifestError(f"{label}.provenance.origin: expected 'original' or 'third_party'")
        for field in ("creator", "description"):
            if not isinstance(provenance[field], str) or not provenance[field].strip():
                raise ManifestError(f"{label}.provenance.{field}: expected a non-empty string")
        if origin == "third_party" and (
            not isinstance(provenance.get("license"), str) or not provenance["license"].strip()
        ):
            raise ManifestError(f"{label}.provenance.license: required for third-party content")
        if "license" in provenance and (
            not isinstance(provenance["license"], str) or not provenance["license"].strip()
        ):
            raise ManifestError(f"{label}.provenance.license: expected a non-empty string")
    return manifest


def read_manifest_source(root_fd: int, source: str, limit: int, label: str) -> bytes:
    """Walk from the held manifest root, never following a source path symlink."""
    parts = PurePosixPath(source).parts
    directory = os.dup(root_fd)
    try:
        for part in parts[:-1]:
            try:
                following = os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
                                    | os.O_NONBLOCK, dir_fd=directory)
            except OSError as error:
                raise ManifestError(f"{label}: cannot open source directory without following a symlink") from error
            os.close(directory)
            directory = following
        return read_regular_file(parts[-1], limit, label, directory_fd=directory)
    finally:
        os.close(directory)


def write_new_file(path: Path, data: bytes) -> None:
    with path.open("xb") as stream:
        stream.write(data)


def canonical_json(document: dict) -> bytes:
    return json.dumps(document, ensure_ascii=False, sort_keys=True, separators=(",", ":")).encode("utf-8") + b"\n"


def hash_regular_file(path: Path, limit: int, label: str) -> str:
    flags = (os.O_RDONLY | getattr(os, "O_CLOEXEC", 0) | getattr(os, "O_NONBLOCK", 0)
             | getattr(os, "O_NOFOLLOW", 0))
    try:
        descriptor = os.open(path, flags)
    except OSError as error:
        raise ManifestError(f"{label}: cannot open file for hashing: {error}") from error
    try:
        metadata = os.fstat(descriptor)
        if not stat.S_ISREG(metadata.st_mode) or metadata.st_size <= 0 or metadata.st_size > limit:
            raise ManifestError(f"{label}: expected a regular file between 1 and {limit} bytes")
        digest = hashlib.sha256()
        total = 0
        while total <= limit:
            chunk = os.read(descriptor, min(1024 * 1024, limit + 1 - total))
            if not chunk:
                break
            digest.update(chunk)
            total += len(chunk)
        if total > limit:
            raise ManifestError(f"{label}: file exceeds the {limit}-byte limit")
        require_stable_read(descriptor, metadata, total, label)
        return digest.hexdigest()
    finally:
        os.close(descriptor)


def publish_staging_directory(staging: Path, destination: Path) -> None:
    if sys.platform != "darwin":
        raise ManifestError("atomic no-replace publication currently requires macOS renameatx_np")
    try:
        renameatx_np = ctypes.CDLL(None, use_errno=True).renameatx_np
    except AttributeError as error:
        raise ManifestError("atomic no-replace publication requires renameatx_np") from error
    renameatx_np.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
    renameatx_np.restype = ctypes.c_int
    directory_fd = os.open(destination.parent, os.O_RDONLY | getattr(os, "O_DIRECTORY", 0)
                           | getattr(os, "O_CLOEXEC", 0))
    try:
        # RENAME_EXCL (0x00000004) is defined by macOS sys/stdio.h.
        result = renameatx_np(directory_fd, os.fsencode(staging.name), directory_fd,
                              os.fsencode(destination.name), 0x00000004)
        if result != 0:
            code = ctypes.get_errno()
            if code == errno.EEXIST:
                raise ManifestError(f"output directory appeared during compilation; refusing to replace it: {destination}")
            raise OSError(code, os.strerror(code), str(destination))
    finally:
        os.close(directory_fd)


def compile_pack(compiler: Path, asset: dict, source_snapshot: Path, source_bytes: bytes,
                 pack_path: Path, *, planar_lod: bool = False) -> bytes:
    write_new_file(source_snapshot, source_bytes)
    started = time.perf_counter()
    label = f"asset {asset['id']!r} source {asset['source']!r}"
    try:
        # Merge and bound both streams; the existing process-group runner
        # handles deadlines and descendant cleanup before staging is removed.
        command = [compiler, "--compile-static-gltf", source_snapshot, pack_path]
        if planar_lod:
            command.append("--planar-lod")
        output = run_phase("asset compiler", command,
                           timeout=120, capture_stdout=True, max_stdout_bytes=MAX_COMPILER_DIAGNOSTIC_BYTES,
                           stdin_target=subprocess.DEVNULL, stderr_target=subprocess.STDOUT)
    except PhaseOutputLimit as error:
        raise ManifestError(f"{label}: compiler diagnostic output exceeded {MAX_COMPILER_DIAGNOSTIC_BYTES} bytes") from error
    except PhaseTimeout as error:
        raise ManifestError(f"{label}: compiler exceeded 120 seconds") from error
    except PhaseFailure as error:
        raise ManifestError(f"{label}: compiler rejected input (exit {error.returncode})") from error
    except (PhaseError, UnicodeDecodeError) as error:
        raise ManifestError(f"{label}: compiler phase failed or emitted malformed diagnostics") from error
    finally:
        source_snapshot.unlink(missing_ok=True)
    elapsed_ms = (time.perf_counter() - started) * 1000
    pack_bytes = read_regular_file(pack_path, MAX_PACK_BYTES, f"compiled pack for {asset['id']!r}")
    if output and output.strip():
        print(output.strip())
    print(f"Asset {asset['id']}: compiler invocation {elapsed_ms:.3f} ms; pack SHA-256 {hashlib.sha256(pack_bytes).hexdigest()}")
    return pack_bytes


def previous_assets(path: Path, digest: str, shared: dict) -> dict:
    raw = read_regular_file(path, 1024 * 1024, "previous manifest")
    if hashlib.sha256(raw).hexdigest() != digest:
        raise ManifestError("previous manifest digest mismatch")
    try:
        lock = json.loads(raw.decode("utf8"), object_pairs_hook=object_without_duplicate_keys,
                          parse_constant=reject_non_json_constant)
    except (ValueError, RecursionError) as error:
        raise ManifestError("invalid previous manifest") from error
    require_object(lock, "previous manifest")
    if any(lock.get(k) != v for k, v in shared.items()):
        return {}
    rows = lock.get("assets")
    if not isinstance(rows, list) or not 1 <= len(rows) <= MAX_ASSETS:
        raise ManifestError("invalid previous asset count")
    index = {}
    for row in rows:
        require_object(row, "previous asset")
        key = row.get("id")
        if not isinstance(key, str) or key in index:
            raise ManifestError("invalid previous asset ID")
        index[key] = row
    return index


def compile_manifest(manifest_path: Path, output_path: Path, compiler_path: Path,
                     reuse: tuple[Path, str] | None = None, *, planar_lod: bool = False) -> None:
    manifest_bytes = read_regular_file(manifest_path, MAX_MANIFEST_BYTES, "manifest")
    manifest = parse_manifest(manifest_bytes, manifest_path)
    manifest_root = manifest_path.parent.resolve()
    assets = sorted(manifest["assets"], key=lambda item: item["id"])

    output = Path(os.path.abspath(output_path))
    if os.path.lexists(output):
        raise ManifestError(f"output directory already exists; refusing to overwrite: {output}")
    compiler = Path(os.path.realpath(compiler_path))
    if not compiler.is_file() or not os.access(compiler, os.X_OK):
        raise ManifestError(f"compiler is not an executable file: {compiler}")
    compiler_hash = hash_regular_file(compiler, MAX_COMPILER_BYTES, "compiler executable")

    driver_path = Path(__file__).resolve()
    phase_runner_path = PHASE_RUNNER_DIRECTORY / "phase_runner.py"
    driver_hash = hash_regular_file(driver_path, MAX_MANIFEST_BYTES, "manifest driver")
    runner_hash = hash_regular_file(phase_runner_path, MAX_MANIFEST_BYTES, "phase runner")
    shared = {
        "schemaVersion": 1,
        "profile": PROFILE,
        "compiler": {
            "sha256": compiler_hash,
            "driverSha256": driver_hash,
            "phaseRunnerSha256": runner_hash,
            "host": {
                "system": platform.system(),
                "release": platform.release(),
                "machine": platform.machine(),
            },
        },
        "conventions": manifest["conventions"],
        "features": manifest["features"],
        "outputFormat": OUTPUT_FORMAT,
    }
    # Compare the entire compiler binding during reuse. A top-level optional
    # field would let a full-detail request reuse an optimized lock.
    if planar_lod:
        shared["compiler"]["geometryProfile"] = "planar-fans-v1"
    previous = previous_assets(*reuse, shared) if reuse else {}
    inputs = []
    total_source_bytes = 0
    root_fd = os.open(manifest_root, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_NONBLOCK)
    try:
        for asset in assets:
            label = f"asset {asset['id']!r} source {asset['source']!r}"
            remaining = MAX_TOTAL_SOURCE_BYTES - total_source_bytes
            if remaining <= 0:
                raise ManifestError(f"{label}: manifest exceeds the {MAX_TOTAL_SOURCE_BYTES}-byte aggregate source limit")
            source_bytes = read_manifest_source(root_fd, asset["source"], min(MAX_SOURCE_BYTES, remaining), label)
            total_source_bytes += len(source_bytes)
            actual_hash = hashlib.sha256(source_bytes).hexdigest()
            if actual_hash != asset["sourceSha256"]:
                raise ManifestError(
                    f"{label}: SHA-256 mismatch; manifest has {asset['sourceSha256']}, source has {actual_hash}"
                )
            inputs.append((asset, source_bytes))
    finally:
        os.close(root_fd)

    output.parent.mkdir(parents=True, exist_ok=True)
    staging = Path(tempfile.mkdtemp(prefix=f".{output.name}.stage-", dir=output.parent))
    try:
        compiled_assets = []
        total_output_bytes = 0
        for index, (asset, source_bytes) in enumerate(inputs):
            source_snapshot = staging / f".source-{index}.gltf"
            pack_name = f"{asset['id']}.mesh.json"
            pack_path = staging / pack_name
            prior = previous.get(asset["id"])
            if reuse and prior and prior.get("sourceSha256") == asset["sourceSha256"]:
                # Derive the filename only from the validated current ID.
                pack_bytes = read_regular_file(reuse[0].parent / pack_name, MAX_PACK_BYTES, "previous pack")
                if (prior.get("pack") != pack_name or prior.get("packBytes") != len(pack_bytes)
                        or prior.get("packSha256") != hashlib.sha256(pack_bytes).hexdigest()):
                    raise ManifestError(f"previous pack mismatch for {pack_name}")
                write_new_file(pack_path, pack_bytes)
                print(f"Asset {asset['id']}: reused verified pack")
            else:
                pack_bytes = compile_pack(compiler, asset, source_snapshot, source_bytes, pack_path,
                                          planar_lod=planar_lod)
            total_output_bytes += len(pack_bytes)
            if total_output_bytes > MAX_TOTAL_OUTPUT_BYTES:
                raise ManifestError(f"manifest exceeds the {MAX_TOTAL_OUTPUT_BYTES}-byte aggregate output limit")
            pack_hash = hashlib.sha256(pack_bytes).hexdigest()
            compiled_assets.append({
                "id": asset["id"],
                "source": asset["source"],
                "sourceSha256": asset["sourceSha256"],
                "provenance": asset["provenance"],
                "pack": pack_name,
                "packSha256": pack_hash,
                "packBytes": len(pack_bytes),
            })
            del pack_bytes

        if hash_regular_file(compiler, MAX_COMPILER_BYTES, "compiler executable") != compiler_hash:
            raise ManifestError("compiler executable changed during compilation; refusing an unidentifiable build")
        if (hash_regular_file(driver_path, MAX_MANIFEST_BYTES, "manifest driver") != driver_hash
                or hash_regular_file(phase_runner_path, MAX_MANIFEST_BYTES, "phase runner") != runner_hash):
            raise ManifestError("manifest driver or phase runner changed during compilation")
        lock = dict(shared, sourceManifestSha256=hashlib.sha256(manifest_bytes).hexdigest(),
                    assets=compiled_assets)
        write_new_file(staging / "compiled-manifest.v1.json", canonical_json(lock))
        if os.path.lexists(output):
            raise ManifestError(f"output directory appeared during compilation; refusing to replace it: {output}")
        publish_staging_directory(staging, output)
        staging = None
        print(f"Compiled manifest v1: {len(compiled_assets)} asset(s), {total_source_bytes} source bytes, "
              f"{total_output_bytes} pack bytes; source manifest SHA-256 {lock['sourceManifestSha256']}.")
    finally:
        if staging is not None:
            shutil.rmtree(staging, ignore_errors=True)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("manifest", type=Path, help="version 1 JSON manifest")
    parser.add_argument("output_directory", type=Path, help="new directory for packs and compiled-manifest.v1.json")
    parser.add_argument("--compiler", required=True, type=Path,
                        help="path to the existing aegis-benchmark executable")
    parser.add_argument("--planar-lod", action="store_true",
                        help="cook a separate reduced level for every asset, failing if any cannot be reduced")
    parser.add_argument("--reuse", nargs=2, metavar=("LOCK", "SHA256"),
                        help="reuse a trusted prior compiled manifest pinned by digest")
    args = parser.parse_args()
    try:
        compile_manifest(args.manifest, args.output_directory, args.compiler,
                         (Path(args.reuse[0]), args.reuse[1]) if args.reuse else None,
                         planar_lod=args.planar_lod)
        if sys.platform == "darwin":
            import resource
            for process, kind in (("driver", resource.RUSAGE_SELF), ("compiler", resource.RUSAGE_CHILDREN)):
                print(f"{process} peak RSS bytes: {resource.getrusage(kind).ru_maxrss}")
    except (ManifestError, OSError) as error:
        print(f"asset manifest error: {error}", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
