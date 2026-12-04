#!/usr/bin/env python3
"""Opt-in test of Blender source, deterministic AEGIS cooks and scoped reuse.

A two-asset synthetic fixture, not a production incremental asset compiler.
All outputs are task-owned. The destination must not already exist.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

REPO = Path(__file__).resolve().parents[1]
ASSETS = ("storefront", "prop")
MAX_FILE = 24 * 1024 * 1024


def sha(path):
    if path.is_symlink() or not path.is_file() or not 0 < path.stat().st_size <= MAX_FILE:
        raise ValueError(f"Missing or invalid fixture dependency: {path}")
    return hashlib.sha256(path.read_bytes()).hexdigest()


def run(args, env):
    result = subprocess.run([str(x) for x in args], check=False, capture_output=True,
                            text=True, timeout=180, env=env)
    if result.returncode:
        raise ValueError(f"Failed {args[0]}: {result.stderr[-2000:]} {result.stdout[-2000:]}")
    return result.stdout


def cook_manifest(source, first, repeat, compiler, env):
    manifest = json.loads((REPO / "Tests/Fixtures/AssetManifestV1/manifest.v1.json").read_text())
    asset = manifest["assets"][0]
    asset["id"] = "storefront.blender.synthetic.v1"
    asset["source"] = "storefront.gltf"
    asset["sourceSha256"] = sha(source / "storefront.gltf")
    asset["provenance"]["description"] = (
        "Original synthetic metric storefront exported by the Blender fixture generator "
        "as self-contained glTF 2.0 JSON for the bounded AEGIS static mesh profile."
    )
    manifest_path = source / "blender-static-manifest.v1.json"
    manifest_path.write_text(json.dumps(manifest, sort_keys=True, indent=2) + "\n", encoding="utf-8")
    for destination in (first, repeat):
        run([sys.executable, REPO / "Scripts/compile-asset-manifest.py", manifest_path, destination,
             "--compiler", compiler], env)
    names = sorted(path.name for path in first.iterdir())
    if names != sorted(path.name for path in repeat.iterdir()):
        raise ValueError("Blender manifest clean compiles published different files")
    if any((first / name).read_bytes() != (repeat / name).read_bytes() for name in names):
        raise ValueError("Blender manifest clean compiles did not match byte-for-byte")
    lock = json.loads((first / "compiled-manifest.v1.json").read_text())
    if len(lock["assets"]) != 1:
        raise ValueError("Blender manifest did not emit one stable asset identity")
    record = lock["assets"][0]
    pack = first / f"{asset['id']}.mesh.json"
    if (lock["sourceManifestSha256"] != sha(manifest_path)
            or lock["compiler"]["sha256"] != sha(compiler)
            or record["id"] != asset["id"] or record["source"] != asset["source"]
            or record["sourceSha256"] != asset["sourceSha256"]
            or record["pack"] != pack.name or record["packSha256"] != sha(pack)
            or record["packBytes"] != pack.stat().st_size):
        raise ValueError("Blender manifest identity does not match its manifest, source, compiler, and pack")
    return {"assetId": record["id"], "sourceSha256": record["sourceSha256"],
            "packSha256": record["packSha256"], "packBytes": record["packBytes"]}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--blender", type=Path, required=True)
    parser.add_argument("--benchmark", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    blender, compiler = args.blender.resolve(strict=True), args.benchmark.resolve(strict=True)
    output = args.output
    if not output.is_absolute() or os.path.lexists(output) or not output.parent.is_dir():
        raise ValueError("Output must be a new absolute directory with an existing parent")
    compiler_hash = sha(compiler)
    env = os.environ.copy()
    with tempfile.TemporaryDirectory(prefix="aegis-fixture-config-") as config:
        env["BLENDER_USER_RESOURCES"] = config
        prefix = [blender, "--background", "--factory-startup", "--disable-autoexec", "--python-exit-code", "1"]
        output.mkdir()
        source_a, source_b = output / "source-a", output / "source-b"
        for source, scale in ((source_a, "1.0"), (source_b, "1.1")):
            run([*prefix, "--python", REPO / "Scripts/generate-blender-storefront.py", "--", source, scale], env)
            if source == source_b:
                # Reuse the same unrelated source, not another save with new
                # Blender metadata, to test an actually unchanged dependency.
                shutil.copyfile(source_a / "prop.blend", source_b / "prop-replacement.blend")
                os.replace(source_b / "prop-replacement.blend", source_b / "prop.blend")
                if sha(source_b / "prop.blend") != sha(source_a / "prop.blend"):
                    raise ValueError("Unrelated source asset changed")
            for name in ASSETS:
                source_file = source / f"{name}.blend"
                source_hash = sha(source_file)
                exported = source / f"export-{name}"
                run([*prefix, source_file, "--python", REPO / "Scripts/generate-blender-storefront.py",
                     "--", "export", name, source_file, exported], env)
                if sha(source_file) != source_hash:
                    raise ValueError("Source changed while exporting")
                shutil.copyfile(exported / f"{name}.gltf", source / f"{name}.gltf")
            world_log = run([*prefix, source / "world.blend", "--python",
                             REPO / "Scripts/check-blender-storefront-world.py", "--", source, scale], env)
            if "LINKED_WORLD" not in world_log:
                raise ValueError("Linked world check did not complete")

        # Test a source change at the same linked path, without rewriting the
        # saved composition. Both evaluated instances must reflect the edit.
        relay = output / "source-relay"
        relay.mkdir()
        for name in ("world.blend", "storefront.blend"):
            shutil.copyfile(source_a / name, relay / name)
        world_hash = sha(relay / "world.blend")
        before_log = run([*prefix, relay / "world.blend", "--python",
                          REPO / "Scripts/check-blender-storefront-world.py", "--", relay, "1.0"], env)
        if "evaluated=2" not in before_log:
            raise ValueError("Initial linked instances were not evaluated")
        shutil.copyfile(source_b / "storefront.blend", relay / "replacement.blend")
        os.replace(relay / "replacement.blend", relay / "storefront.blend")
        if sha(relay / "storefront.blend") != sha(source_b / "storefront.blend"):
            raise ValueError("Linked relay source differs from re-exported source")
        after_log = run([*prefix, relay / "world.blend", "--python",
                         REPO / "Scripts/check-blender-storefront-world.py", "--", relay, "1.1"], env)
        if "evaluated=2" not in after_log or sha(relay / "world.blend") != world_hash:
            raise ValueError("Updated linked source did not reach two unchanged composition instances")
        first, repeat, second = (output / name for name in ("first", "clean-repeat", "second"))

        def cook(source, destination, previous=None):
            inputs = {name: sha(source / f"{name}.gltf") for name in ASSETS}
            if sha(compiler) != compiler_hash:
                raise ValueError("Compiler changed")
            old = json.loads((previous / "receipt.json").read_text()) if previous else None
            if old and old["compilerSha256"] != compiler_hash:
                raise ValueError("Previous compiler differs")
            for name in ASSETS:
                if old and sha(previous / f"{name}.mesh") != old["assets"][name]["packSha256"]:
                    raise ValueError("Cached pack changed")
            with tempfile.TemporaryDirectory(prefix=".cook-", dir=output) as tmp:
                stage = Path(tmp)
                assets, compiled, reused = {}, [], []
                for name in ASSETS:
                    target = stage / f"{name}.mesh"
                    if old and old["assets"][name]["sourceSha256"] == inputs[name]:
                        shutil.copyfile(previous / f"{name}.mesh", target)
                        reused.append(name)
                    else:
                        run([compiler, "--compile-static-gltf", source / f"{name}.gltf", target, "--binary"], env)
                        compiled.append(name)
                    assets[name] = {"sourceSha256": inputs[name], "packSha256": sha(target)}
                receipt = {"schemaVersion": 1, "compilerSha256": compiler_hash, "assets": assets,
                           "compiled": compiled, "reused": reused}
                (stage / "receipt.json").write_text(json.dumps(receipt, indent=2, sort_keys=True) + "\n")
                if os.path.lexists(destination):
                    raise ValueError("Refusing existing output")
                stage.rename(destination)
            return receipt

        first_receipt = cook(source_a, first)
        clean = cook(source_a, repeat)
        if first_receipt != clean or any(sha(first / f"{n}.mesh") != sha(repeat / f"{n}.mesh") for n in ASSETS):
            raise ValueError("Identical clean builds are not deterministic")
        changed = cook(source_b, second, first)
        if changed["compiled"] != ["storefront"] or changed["reused"] != ["prop"]:
            raise ValueError("Unexpected incremental work")
        if changed["assets"]["storefront"]["packSha256"] == first_receipt["assets"]["storefront"]["packSha256"]:
            raise ValueError("Changed source did not change compiled storefront")
        if changed["assets"]["prop"] != first_receipt["assets"]["prop"]:
            raise ValueError("Unrelated prop was changed")
        manifest_receipt = cook_manifest(source_a, output / "manifest-first", output / "manifest-repeat",
                                         compiler, env)
        missing = output / "missing-source"
        missing.mkdir()
        shutil.copyfile(source_b / "storefront.gltf", missing / "storefront.gltf")
        try:
            cook(missing, output / "rejected", first)
        except ValueError as error:
            if "Missing or invalid fixture dependency" not in str(error):
                raise
        else:
            raise ValueError("Missing dependency was not rejected")
        if os.path.lexists(output / "rejected") or sha(first / "storefront.mesh") != first_receipt["assets"]["storefront"]["packSha256"]:
            raise ValueError("Failed cook changed last-good output")
        # A tampered cache is never accepted merely because its source hash matches.
        corrupted = output / "corrupted-cache"
        shutil.copytree(first, corrupted)
        with (corrupted / "prop.mesh").open("ab") as damaged:
            damaged.write(b"corrupt")
        try:
            cook(source_b, output / "rejected-cache", corrupted)
        except ValueError as error:
            if "Cached pack changed" not in str(error):
                raise
        else:
            raise ValueError("Tampered cached dependency was not rejected")
        if os.path.lexists(output / "rejected-cache") or sha(first / "prop.mesh") != first_receipt["assets"]["prop"]["packSha256"]:
            raise ValueError("Cache failure changed last-good output")
        identity = {
            "blenderVersion": run([blender, "--version"], env).splitlines()[0],
            "generatorSha256": sha(REPO / "Scripts/generate-blender-storefront.py"),
            "worldCheckerSha256": sha(REPO / "Scripts/check-blender-storefront-world.py"),
            "compilerSha256": compiler_hash,
            "worldSha256": world_hash,
            "manifestBridge": manifest_receipt,
            "sourceA": {name: sha(source_a / name) for name in ("storefront.blend", "storefront.gltf", "prop.blend", "prop.gltf")},
            "sourceB": {name: sha(source_b / name) for name in ("storefront.blend", "storefront.gltf", "prop.blend", "prop.gltf")},
        }
        (output / "identity.json").write_text(json.dumps(identity, indent=2, sort_keys=True) + "\n")
        print(json.dumps({"status": "passed", "cleanCompiles": 2, "changed": changed["compiled"],
                          "reused": changed["reused"], "missingDependency": "rejected",
                          "lastGood": "unchanged", "linkedInstancesUpdated": 2,
                          "linkedWorldHashUnchanged": True, "tamperedCache": "rejected",
                          "manifestAssetId": manifest_receipt["assetId"],
                          "manifestPackBytes": manifest_receipt["packBytes"],
                          "output": str(output)}, sort_keys=True))


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, subprocess.TimeoutExpired) as error:
        print(f"Storefront cook fixture failed: {error}", file=sys.stderr)
        sys.exit(1)
