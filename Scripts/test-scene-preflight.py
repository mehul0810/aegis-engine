#!/usr/bin/env python3
"""Exercise the headless scene preflight as a consuming game's command-line caller."""

import argparse
import json
import subprocess
import tempfile
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
MESH_FIXTURE = ROOT / "Examples" / "SceneDocumentConsumer" / "mesh-9.json"


def require(condition: bool, message: str) -> None:
    if not condition:
        raise SystemExit(message)


def view(identifier: int) -> dict:
    return {
        "identifier": identifier,
        "camera": {
            "positionMeters": [0, 0, 0],
            "orientationXYZW": [0, 0, 0, 1],
        },
        "projection": {
            "verticalFieldOfViewRadians": 1.0471976,
            "aspectRatio": 1.7777778,
            "nearPlaneMeters": 0.1,
            "farPlaneMeters": 1000,
        },
        "worldOriginMeters": [0, 0, 0],
        "maximumAxisOffsetMeters": 100,
        "visibilityMask": 1,
    }


def instance(identifier: int, mesh_identifier: int, position: list[int]) -> dict:
    return {
        "identifier": identifier,
        "entityIdentifier": 10_000 + identifier,
        "meshIdentifier": mesh_identifier,
        "positionMeters": position,
        "orientationXYZW": [0, 0, 0, 1],
        "scale": [1, 1, 1],
        "visibilityMask": 1,
    }


def write_json(path: Path, value: object) -> None:
    path.write_text(json.dumps(value, separators=(",", ":")) + "\n", encoding="utf-8")


def invoke(binary: Path, *arguments: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run([str(binary), *arguments], check=False, capture_output=True, text=True)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path, help="Built aegis-scene executable")
    args = parser.parse_args()
    binary = args.binary.resolve()
    require(binary.is_file(), f"Preflight executable is missing: {binary}")

    scene = {
        "schemaVersion": 1,
        "views": [view(17), view(29)],
        "instances": [
            instance(101, 9, [0, 0, -3]),
            instance(102, 42, [1, 0, -3]),
            instance(103, 9, [-1, 0, -3]),
        ],
    }

    with tempfile.TemporaryDirectory(prefix="aegis-scene-preflight-", dir="/private/tmp") as temporary:
        root = Path(temporary)
        scene_path = root / "district.json"
        manifest_path = root / "scene-assets.v1.json"
        write_json(scene_path, scene)
        (root / "mesh-9.json").write_bytes(MESH_FIXTURE.read_bytes())
        (root / "mesh-42.json").write_bytes(MESH_FIXTURE.read_bytes())

        manifest = {
            "schemaVersion": 1,
            "assets": [
                {"meshIdentifier": 9, "path": "mesh-9.json"},
                {"meshIdentifier": 42, "path": "mesh-42.json"},
            ],
        }
        write_json(manifest_path, manifest)

        text_result = invoke(binary, "validate", "--scene", str(scene_path),
                             "--manifest", str(manifest_path))
        require(text_result.returncode == 0,
                f"Valid multi-view scene failed in text mode:\n{text_result.stdout}\n{text_result.stderr}")
        require("Scene preflight passed (validate)." in text_result.stdout
                and "Views: 2 [17, 29]" in text_result.stdout
                and "Instances: 3; unique meshes: 9, 42" in text_result.stdout,
                f"Text report omitted scene details:\n{text_result.stdout}")

        json_result = invoke(binary, "inspect", "--scene", str(scene_path),
                             "--manifest", str(manifest_path), "--format", "json")
        require(json_result.returncode == 0,
                f"Valid multi-view scene failed in JSON mode:\n{json_result.stdout}\n{json_result.stderr}")
        report = json.loads(json_result.stdout)
        require(report.get("schemaVersion") == 1 and report.get("command") == "inspect"
                and report.get("status") == "valid",
                f"Valid machine-readable report has the wrong status: {report}")
        require(report.get("scene", {}).get("viewIdentifiers") == [17, 29]
                and report.get("scene", {}).get("instanceCount") == 3
                and report.get("scene", {}).get("meshIdentifiers") == [9, 42],
                f"Valid machine-readable report omitted scene identifiers: {report}")
        resolved = report.get("assetManifest", {}).get("resolvedAssets", [])
        require([asset.get("identifier") for asset in resolved] == [9, 42]
                and all(asset.get("vertexCount", 0) > 0 for asset in resolved),
                f"Valid machine-readable report omitted resolved game assets: {report}")
        require("render" not in report, "Headless preflight must not run or report a GPU frame.")

        missing_manifest = {
            "schemaVersion": 1,
            "assets": [{"meshIdentifier": 9, "path": "mesh-9.json"}],
        }
        write_json(manifest_path, missing_manifest)
        missing_result = invoke(binary, "validate", "--scene", str(scene_path),
                                "--manifest", str(manifest_path), "--format", "json")
        require(missing_result.returncode == 1,
                f"Missing mesh reference must exit nonzero: {missing_result.returncode} {missing_result.stdout}")
        missing_report = json.loads(missing_result.stdout)
        diagnostics = missing_report.get("diagnostics", [])
        require(missing_report.get("status") == "invalid" and len(diagnostics) == 1,
                f"Missing mesh reference did not return one stable diagnostic: {missing_report}")
        diagnostic = diagnostics[0]
        require(diagnostic.get("code") == "asset.missing"
                and diagnostic.get("scene") == str(scene_path)
                and diagnostic.get("view") == 17
                and diagnostic.get("instance") == 102
                and diagnostic.get("asset") == 42
                and diagnostic.get("sourceField") == "instances[1].meshIdentifier"
                and "manifest has no mapping" in diagnostic.get("message", ""),
                f"Missing mesh diagnostic did not identify its exact source reference: {diagnostic}")

        invalid_view_scene = json.loads(json.dumps(scene))
        invalid_view_scene["views"][1]["projection"]["farPlaneMeters"] = 0.05
        write_json(scene_path, invalid_view_scene)
        invalid_view_result = invoke(binary, "validate", "--scene", str(scene_path),
                                     "--manifest", str(manifest_path), "--format", "json")
        require(invalid_view_result.returncode == 1,
                f"An invalid view must exit nonzero: {invalid_view_result.returncode} {invalid_view_result.stdout}")
        invalid_view_report = json.loads(invalid_view_result.stdout)
        invalid_view_diagnostics = invalid_view_report.get("diagnostics", [])
        require(len(invalid_view_diagnostics) == 1
                and invalid_view_diagnostics[0].get("code") == "view.invalid"
                and invalid_view_diagnostics[0].get("view") == 29
                and invalid_view_diagnostics[0].get("sourceField") == "views[1].projection.farPlaneMeters",
                f"Invalid view did not identify its exact source field: {invalid_view_report}")

        invalid_instance_scene = json.loads(json.dumps(scene))
        invalid_instance_scene["instances"][1]["scale"] = [0, 1, 1]
        write_json(scene_path, invalid_instance_scene)
        invalid_instance_result = invoke(binary, "validate", "--scene", str(scene_path),
                                          "--manifest", str(manifest_path), "--format", "json")
        require(invalid_instance_result.returncode == 1,
                f"An invalid instance must exit nonzero: {invalid_instance_result.returncode} {invalid_instance_result.stdout}")
        invalid_instance_report = json.loads(invalid_instance_result.stdout)
        invalid_instance_diagnostics = invalid_instance_report.get("diagnostics", [])
        require(len(invalid_instance_diagnostics) == 1
                and invalid_instance_diagnostics[0].get("code") == "instance.invalid"
                and invalid_instance_diagnostics[0].get("instance") == 102
                and invalid_instance_diagnostics[0].get("asset") == 42
                and invalid_instance_diagnostics[0].get("sourceField") == "instances[1].scale",
                f"Invalid instance did not identify its exact source field: {invalid_instance_report}")

        oversized_vector_scene = json.loads(json.dumps(scene))
        oversized_vector_scene["views"][0]["camera"]["positionMeters"] = [0] * 500_000
        write_json(scene_path, oversized_vector_scene)
        oversized_vector_result = invoke(binary, "validate", "--scene", str(scene_path),
                                         "--manifest", str(manifest_path), "--format", "json")
        require(oversized_vector_result.returncode == 1,
                f"An oversized scene vector must exit nonzero: {oversized_vector_result.returncode}")
        oversized_vector_report = json.loads(oversized_vector_result.stdout)
        require(oversized_vector_report.get("status") == "invalid"
                and len(oversized_vector_report.get("diagnostics", [])) == 1
                and oversized_vector_report["diagnostics"][0].get("sourceField") == "$",
                f"An over-budget vector should stop at the bounded scene gate: {oversized_vector_report}")

        deep_scene = json.loads(json.dumps(scene))
        nested_value: object = 0
        for _ in range(10):
            nested_value = [nested_value]
        deep_scene["unknownNestedField"] = nested_value
        write_json(scene_path, deep_scene)
        deep_result = invoke(binary, "validate", "--scene", str(scene_path),
                             "--manifest", str(manifest_path), "--format", "json")
        require(deep_result.returncode == 1,
                f"An excessively nested scene must exit nonzero: {deep_result.returncode}")
        deep_report = json.loads(deep_result.stdout)
        require(deep_report.get("status") == "invalid"
                and len(deep_report.get("diagnostics", [])) == 1
                and deep_report["diagnostics"][0].get("code") == "scene.malformed"
                and deep_report["diagnostics"][0].get("sourceField") == "$",
                f"Deep nesting should stop at the bounded scene gate: {deep_report}")

        write_json(scene_path, scene)

        unsafe_manifest = {
            "schemaVersion": 1,
            "assets": [
                {"meshIdentifier": 9, "path": "../outside.json"},
                {"meshIdentifier": 42, "path": "mesh-42.json"},
            ],
        }
        write_json(manifest_path, unsafe_manifest)
        unsafe_result = invoke(binary, "validate", "--scene", str(scene_path),
                               "--manifest", str(manifest_path), "--format", "json")
        require(unsafe_result.returncode == 1,
                f"Parent traversal must exit nonzero: {unsafe_result.returncode} {unsafe_result.stdout}")
        unsafe_report = json.loads(unsafe_result.stdout)
        unsafe_diagnostics = unsafe_report.get("diagnostics", [])
        require(len(unsafe_diagnostics) == 1
                and unsafe_diagnostics[0].get("code") == "manifest.unsafe_path"
                and unsafe_diagnostics[0].get("asset") == 9
                and unsafe_diagnostics[0].get("sourceField") == "assets[0].path",
                f"Unsafe manifest path did not receive an exact diagnostic: {unsafe_report}")

        with tempfile.TemporaryDirectory(prefix="aegis-scene-preflight-outside-", dir="/private/tmp") as outside:
            outside_dir = Path(outside)
            (outside_dir / "mesh-9.json").write_bytes(MESH_FIXTURE.read_bytes())
            (root / "linked-assets").symlink_to(outside_dir, target_is_directory=True)
            symlink_manifest = {
                "schemaVersion": 1,
                "assets": [
                    {"meshIdentifier": 9, "path": "linked-assets/mesh-9.json"},
                    {"meshIdentifier": 42, "path": "mesh-42.json"},
                ],
            }
            write_json(manifest_path, symlink_manifest)
            symlink_result = invoke(binary, "validate", "--scene", str(scene_path),
                                    "--manifest", str(manifest_path), "--format", "json")
            require(symlink_result.returncode == 1,
                    f"An ancestor symlink outside the manifest directory must exit nonzero: {symlink_result.returncode} {symlink_result.stdout}")
            symlink_report = json.loads(symlink_result.stdout)
            symlink_diagnostics = symlink_report.get("diagnostics", [])
            require(len(symlink_diagnostics) == 1
                    and symlink_diagnostics[0].get("code") == "manifest.unsafe_path"
                    and symlink_diagnostics[0].get("asset") == 9
                    and symlink_diagnostics[0].get("sourceField") == "assets[0].path",
                    f"Ancestor symlink did not receive an exact containment diagnostic: {symlink_report}")

    print("Scene preflight CLI regression passed: text and JSON success, multi-view IDs, exact asset, view, and instance diagnostics, bounded oversized and deep scene rejection, lexical traversal, and ancestor-symlink containment.")


if __name__ == "__main__":
    main()
