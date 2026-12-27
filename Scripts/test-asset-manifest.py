#!/usr/bin/env python3
"""Exercise the versioned offline asset manifest through the Swift compiler CLI."""

from __future__ import annotations

import hashlib
import importlib.util
import json
import os
import re
import runpy
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path


REPOSITORY = Path(__file__).resolve().parents[1]
MANIFEST = REPOSITORY / "Tests/Fixtures/AssetManifestV1/manifest.v1.json"
SOURCE = MANIFEST.parent / "street-corner.gltf"
COMPILER_SCRIPT = REPOSITORY / "Scripts/compile-asset-manifest.py"


def run_compiler(manifest: Path, output: Path, executable: Path,
                 timeout: float = 30) -> tuple[subprocess.CompletedProcess, float]:
    started = time.perf_counter()
    result = subprocess.run(
        [sys.executable, str(COMPILER_SCRIPT), str(manifest), str(output), "--compiler", str(executable)],
        capture_output=True,
        text=True,
        check=False,
        timeout=timeout,
    )
    return result, (time.perf_counter() - started) * 1000


def require(condition: bool, message: str) -> None:
    if not condition:
        raise SystemExit(message)


def load_json(path: Path):
    return json.loads(path.read_text(encoding="utf-8"))


def copy_fixture(destination: Path) -> tuple[Path, Path]:
    destination.mkdir()
    copied_manifest = destination / MANIFEST.name
    copied_source = destination / SOURCE.name
    shutil.copyfile(MANIFEST, copied_manifest)
    shutil.copyfile(SOURCE, copied_source)
    return copied_manifest, copied_source


def load_build_tool():
    spec = importlib.util.spec_from_file_location("asset_manifest_build_tool", COMPILER_SCRIPT)
    if spec is None or spec.loader is None:
        raise SystemExit("could not load the asset manifest publication helper")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def check_incremental(root: Path, executable: Path, alternate: Path | None) -> None:
    manifest, source = copy_fixture(root / "incremental")
    data = load_json(manifest)
    first = data["assets"][0]
    second = dict(first, id="prop", source="prop.gltf")
    data["assets"].append(second)
    shutil.copyfile(source, manifest.parent / second["source"])
    manifest.write_text(json.dumps(data))

    tool = executable

    def build(name, expected, previous=None, error=None):
        output = root / name
        command = [sys.executable, str(COMPILER_SCRIPT), str(manifest), str(output), "--compiler", str(tool)]
        if previous:
            lock, digest = previous
            command.extend(["--reuse", str(lock), digest])
        start = time.perf_counter()
        result = subprocess.run(command, capture_output=True, text=True, timeout=30)
        elapsed = (time.perf_counter() - start) * 1000
        require(result.stdout.count(": compiler invocation ") == expected, f"{name}: unexpected compiler count {result.stderr}")
        rss = [int(value) for value in re.findall(r"peak RSS bytes: ([0-9]+)", result.stdout)]
        print(f"{name}: {expected} invocations, {elapsed:.2f} ms, RSS bytes {rss}")
        if alternate:
            require(elapsed <= 5000, f"{name}: build time exceeded")
            if not error:
                require(len(rss) == 2 and 0 < rss[0] <= 128 * 1024**2
                        and (not expected or 0 < rss[1] <= 128 * 1024**2), f"{name}: RSS missing or excessive")
        if error:
            require(result.returncode == 2 and error in result.stderr and not output.exists(),
                    f"{name}: failed to reject stale cache cleanly")
            return
        require(result.returncode == 0, result.stderr)
        lock = output / "compiled-manifest.v1.json"
        return lock, hashlib.sha256(lock.read_bytes()).hexdigest()

    def contents(entry):
        return {p.name: p.read_bytes() for p in entry[0].parent.iterdir()}

    initial = build("original", 2)
    require(contents(build("unchanged", 0, initial)) == contents(initial), "unchanged output drift")
    model = load_json(source)
    model["materials"][0]["pbrMetallicRoughness"]["roughnessFactor"] = 0.3
    source.write_text(json.dumps(model))
    first["sourceSha256"] = hashlib.sha256(source.read_bytes()).hexdigest()
    manifest.write_text(json.dumps(data))
    edited = build("edited", 1, initial)
    require(contents(edited) == contents(build("clean-edit", 2)), "incremental edit differs")
    require(contents(edited)[first["id"] + ".mesh.json"] != contents(initial)[first["id"] + ".mesh.json"],
            "material change had no effect")
    if alternate:
        tool = alternate
    else:
        # Simulate a lock from a different compiler in the single-binary CI run.
        stale = load_json(edited[0])
        stale["compiler"]["sha256"] = "0" * 64
        edited[0].write_text(json.dumps(stale))
        edited = edited[0], hashlib.sha256(edited[0].read_bytes()).hexdigest()
    shared = build("shared", 2, edited)
    reference = contents(build("clean-shared", 2))
    require(contents(shared) == reference, "compiler invalidation differs")
    build("wrong-lock", 0, (shared[0], "0" * 64), "digest mismatch")
    (shared[0].parent / "prop.mesh.json").write_bytes(b"damaged")
    build("damaged", 0, shared, "previous pack mismatch")
    require(contents(build("recovered", 2)) == reference, "failed to recover")


def check_planar_reuse(root: Path, executable: Path) -> None:
    helpers = runpy.run_path(str(Path(__file__).with_name("test-static-gltf-compiler.py")))
    manifest, source = copy_fixture(root / "fans")
    data = load_json(manifest)
    source.write_text(json.dumps(helpers["fixture"](planar_fans=True)))
    data["assets"][0]["sourceSha256"] = hashlib.sha256(source.read_bytes()).hexdigest()
    manifest.write_text(json.dumps(data))

    def cook(label, reduced, previous=None, expect_hit=False, expected_failure=False):
        out = root / label
        command = [sys.executable, str(COMPILER_SCRIPT), str(manifest), str(out), "--compiler", str(executable)]
        if reduced:
            command.append("--planar-lod")
        if previous is not None:
            command += ["--reuse", str(previous), hashlib.sha256(previous.read_bytes()).hexdigest()]
        result = subprocess.run(command, capture_output=True, timeout=30)
        if expected_failure:
            require(result.returncode != 0 and not out.exists() and b"unreduced" in result.stderr,
                    f"Expected refusal of the whole LOD batch: {result.stderr}")
            return
        require(result.returncode == 0, result.stderr)
        require(result.stdout.count(b"reused verified pack") == int(expect_hit), "Unexpected LOD reuse")
        lock = out / "compiled-manifest.v1.json"
        row = load_json(lock)
        expected = "planar-fans-v1" if reduced else None
        require(row["compiler"].get("geometryProfile") == expected, "Wrong cook profile")
        mesh = load_json(out / row["assets"][0]["pack"])
        require(len(mesh["indices"]) == (12 if reduced else 24), "Wrong detail level")
        return lock

    original = cook("dense", False)
    lod = cook("lod", True, original)
    repeat = cook("same-lod", True, lod, expect_hit=True)
    restored = cook("restore-dense", False, repeat)
    require(original.read_bytes() == restored.read_bytes() and lod.read_bytes() == repeat.read_bytes(),
            "Detail selection changed the result of an equivalent clean cook")
    # A successful first asset must not leak a partial batch after the
    # second asset refuses reduction.
    extra = source.parent / "unreduced.gltf"
    extra.write_text(json.dumps(helpers["fixture"]()))
    data["assets"].append(dict(data["assets"][0], id="unreduced", source=extra.name,
                               sourceSha256=hashlib.sha256(extra.read_bytes()).hexdigest()))
    manifest.write_text(json.dumps(data))
    cook("partial-lod", True, expected_failure=True)
    data["assets"].pop()
    manifest.write_text(json.dumps(data))
    recovered = cook("retry-lod", True)
    require(lod.read_bytes() == recovered.read_bytes(), "Clean LOD did not recover")
    print("Planar cook, geometry profile invalidation, atomic refusal and verified same-level reuse passed.")


def main() -> None:
    if len(sys.argv) not in (2, 3):
        raise SystemExit("usage: test-asset-manifest.py /path/to/aegis-benchmark [alternate-benchmark]")
    executable = Path(sys.argv[1]).resolve()
    if not executable.is_file():
        raise SystemExit(f"compiler executable not found: {executable}")

    with tempfile.TemporaryDirectory(prefix="aegis-asset-manifest-") as temporary:
        root = Path(temporary)
        check_incremental(root, executable, Path(sys.argv[2]).resolve() if len(sys.argv) == 3 else None)
        check_planar_reuse(root, executable)
        outputs = [root / "first-build", root / "second-build"]
        elapsed_ms = []
        for output in outputs:
            result, elapsed = run_compiler(MANIFEST, output, executable)
            elapsed_ms.append(elapsed)
            if result.returncode != 0:
                raise SystemExit(f"valid manifest failed:\n{result.stdout}{result.stderr}")

        first_files = sorted(path.name for path in outputs[0].iterdir())
        second_files = sorted(path.name for path in outputs[1].iterdir())
        require(first_files == second_files == [
            "compiled-manifest.v1.json", "street.corner.synthetic.v1.mesh.json"
        ], "clean compiles emitted an unexpected file set")
        for filename in first_files:
            require((outputs[0] / filename).read_bytes() == (outputs[1] / filename).read_bytes(),
                    f"clean compiles differed byte-for-byte in {filename}")

        source_bytes = SOURCE.read_bytes()
        pack_path = outputs[0] / "street.corner.synthetic.v1.mesh.json"
        pack_bytes = pack_path.read_bytes()
        lock = load_json(outputs[0] / "compiled-manifest.v1.json")
        pack = load_json(pack_path)
        entry = lock["assets"][0]
        require(lock["schemaVersion"] == 1 and lock["profile"] == "aegis-static-gltf-v1",
                "compiled manifest lost its versioned profile")
        require(lock["sourceManifestSha256"] == hashlib.sha256(MANIFEST.read_bytes()).hexdigest(),
                "compiled manifest source hash did not match the input manifest")
        compiler_hash = hashlib.sha256()
        with executable.open("rb") as compiler_stream:
            for chunk in iter(lambda: compiler_stream.read(1024 * 1024), b""):
                compiler_hash.update(chunk)
        require(lock["compiler"]["sha256"] == compiler_hash.hexdigest()
                and set(lock["compiler"]["host"]) == {"system", "release", "machine"},
                "compiled manifest did not identify its compiler and host environment")
        require(entry["sourceSha256"] == hashlib.sha256(source_bytes).hexdigest(),
                "source content hash did not match the fixture bytes")
        require(entry["packSha256"] == hashlib.sha256(pack_bytes).hexdigest()
                and entry["packBytes"] == len(pack_bytes), "compiled pack hash or byte count was incorrect")
        require(entry["provenance"]["origin"] == "original", "fixture provenance was not preserved")
        require(pack.get("version") == 6 and len(pack.get("vertices", [])) == 8
                and len(pack.get("indices", [])) == 12 and len(pack.get("materials", [])) == 2
                and len(pack.get("submeshes", [])) == 2,
                "compiled V6 pack did not contain the expected two-surface street-corner fixture")

        unsupported_root = root / "unsupported-input"
        unsupported_manifest, unsupported_source = copy_fixture(unsupported_root)
        unsupported_document = load_json(unsupported_source)
        unsupported_document["buffers"][0]["uri"] = "../external.bin"
        unsupported_source.write_text(json.dumps(unsupported_document, sort_keys=True, separators=(",", ":")) + "\n",
                                      encoding="utf-8")
        unsupported_manifest_document = load_json(unsupported_manifest)
        unsupported_manifest_document["assets"][0]["sourceSha256"] = hashlib.sha256(
            unsupported_source.read_bytes()).hexdigest()
        unsupported_manifest.write_text(json.dumps(unsupported_manifest_document, sort_keys=True, indent=2) + "\n",
                                        encoding="utf-8")
        unsupported_output = root / "unsupported-output"
        result, _ = run_compiler(unsupported_manifest, unsupported_output, executable)
        require(result.returncode != 0 and "street.corner.synthetic.v1" in result.stderr
                and "street-corner.gltf" in result.stderr and not unsupported_output.exists(),
                "unsupported external-resource input did not fail cleanly with source context")

        stale_root = root / "stale-source-hash"
        stale_manifest, stale_source = copy_fixture(stale_root)
        stale_source.write_bytes(stale_source.read_bytes() + b" ")
        stale_output = root / "stale-output"
        result, _ = run_compiler(stale_manifest, stale_output, executable)
        require(result.returncode != 0 and "SHA-256 mismatch" in result.stderr and not stale_output.exists(),
                "manifest source hash mismatch was not rejected before compilation")

        path_root = root / "dot-segment-path"
        path_manifest, _ = copy_fixture(path_root)
        path_document = load_json(path_manifest)
        path_document["assets"][0]["source"] = "./street-corner.gltf"
        path_manifest.write_text(json.dumps(path_document, sort_keys=True, indent=2) + "\n", encoding="utf-8")
        path_output = root / "dot-segment-output"
        result, _ = run_compiler(path_manifest, path_output, executable)
        require(result.returncode != 0 and "dot segments" in result.stderr and not path_output.exists(),
                "manifest dot-segment source path was not rejected before compilation")

        fifo_root = root / "fifo-source"
        fifo_manifest, fifo_source = copy_fixture(fifo_root)
        fifo_source.unlink()
        os.mkfifo(fifo_source)
        fifo_output = root / "fifo-output"
        result, _ = run_compiler(fifo_manifest, fifo_output, executable, timeout=5)
        require(result.returncode != 0 and "regular file" in result.stderr and not fifo_output.exists(),
                "named-pipe source was not rejected promptly as a non-regular file")

        deep_manifest = root / "deeply-nested.json"
        deep_manifest.write_text("[" * 1500 + "0" + "]" * 1500, encoding="utf-8")
        deep_output = root / "deep-output"
        result, _ = run_compiler(deep_manifest, deep_output, executable, timeout=5)
        require(result.returncode != 0 and "Traceback" not in result.stderr and not deep_output.exists(),
                "deeply nested JSON did not fail cleanly without a traceback")

        surrogate_root = root / "invalid-unicode"
        surrogate_manifest, _ = copy_fixture(surrogate_root)
        surrogate_document = load_json(surrogate_manifest)
        surrogate_document["assets"][0]["provenance"]["creator"] = "\ud800"
        surrogate_manifest.write_text(json.dumps(surrogate_document, sort_keys=True, indent=2) + "\n",
                                       encoding="utf-8")
        surrogate_output = root / "surrogate-output"
        result, _ = run_compiler(surrogate_manifest, surrogate_output, executable, timeout=5)
        require(result.returncode != 0 and "valid Unicode" in result.stderr
                and "Traceback" not in result.stderr and not surrogate_output.exists(),
                "lone-surrogate manifest string did not fail cleanly")

        existing_output = root / "existing-output"
        existing_output.mkdir()
        marker = existing_output / "keep.txt"
        marker.write_text("preserve", encoding="utf-8")
        result, _ = run_compiler(MANIFEST, existing_output, executable)
        require(result.returncode != 0 and marker.read_text(encoding="utf-8") == "preserve",
                "compiler overwrote an existing output directory")

        build_tool = load_build_tool()
        raced_stage = root / "raced-stage"
        raced_stage.mkdir()
        staged_file = raced_stage / "compiled-manifest.v1.json"
        staged_file.write_text("complete", encoding="utf-8")
        raced_output = root / "raced-output"
        require(not build_tool.os.path.lexists(raced_output), "race fixture destination was not initially absent")
        raced_output.mkdir()  # Simulate another writer creating an empty target after preflight.
        try:
            build_tool.publish_staging_directory(raced_stage, raced_output)
        except build_tool.ManifestError as error:
            require("refusing to replace" in str(error), "race rejection did not explain the no-replace result")
        else:
            raise SystemExit("atomic publication replaced a destination created after preflight")
        require(raced_output.is_dir() and not list(raced_output.iterdir()) and staged_file.read_text() == "complete",
                "race rejection changed the existing output or lost the staged compilation")

    print(
        "Asset manifest v1: clean builds matched byte-for-byte; source, manifest, pack, and compiler identity verified; "
        f"pack={entry['packBytes']} bytes; end-to-end invocation times={elapsed_ms[0]:.3f} ms and "
        f"{elapsed_ms[1]:.3f} ms; unsupported external resource, stale hash, FIFO, malformed Unicode/depth, "
        "destination race, and overwrite rejection passed. "
        "No GPU upload measurement was performed."
    )


if __name__ == "__main__":
    main()
