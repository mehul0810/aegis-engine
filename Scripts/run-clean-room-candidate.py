#!/usr/bin/env python3
"""Build and run the clean-room route against the current AEGIS checkout."""

import json
import argparse
import os
import re
import subprocess
import tempfile
from pathlib import Path
from typing import Optional


ROOT = Path(__file__).absolute().parents[1]
SOURCE = ROOT / "Examples" / "CleanRoomGame" / "Sources" / "CleanRoomGame" / "main.swift"
SCENE_PROBE_SOURCE = ROOT / "Examples" / "SceneDocumentConsumer" / "main.swift"
SCENE_PROBE_FIXTURE = ROOT / "Examples" / "SceneDocumentConsumer" / "scene-v1.json"
SCENE_MESH_FIXTURE = ROOT / "Examples" / "SceneDocumentConsumer" / "mesh-9.json"


def run_target(package: Path, target: str, disable_swiftpm_sandbox: bool,
               environment: Optional[dict]) -> dict:
    command = ["swift", "run"]
    if disable_swiftpm_sandbox:
        command.append("--disable-sandbox")
    command.extend(["-c", "debug", "--package-path", str(package), target])
    result = subprocess.run(command, check=False, capture_output=True, text=True, env=environment)
    if result.returncode != 0:
        raise SystemExit(
            f"Candidate-checkout consumer {target} build/run failed.\n"
            f"stdout:\n{result.stdout.strip()}\n"
            f"stderr:\n{result.stderr.strip()}"
        )
    try:
        return json.loads(result.stdout)
    except json.JSONDecodeError as error:
        raise SystemExit(
            f"Candidate-checkout consumer {target} did not emit its JSON report.\n"
            f"stdout:\n{result.stdout.strip()}\n"
            f"stderr:\n{result.stderr.strip()}"
        ) from error


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--disable-swiftpm-sandbox",
        action="store_true",
        help="Disable SwiftPM's subprocess sandbox for constrained local environments.",
    )
    parser.add_argument(
        "--require-metal",
        action="store_true",
        help="Fail if the candidate scene cannot complete its same-frame Metal readback.",
    )
    args = parser.parse_args()

    with tempfile.TemporaryDirectory(prefix="aegis-candidate-consumer-", dir="/private/tmp") as temporary:
        package = Path(temporary)
        (package / "candidate-engine").symlink_to(ROOT, target_is_directory=True)
        sources = package / "Sources" / "CleanRoomGame"
        sources.mkdir(parents=True)
        sources.joinpath("main.swift").write_bytes(SOURCE.read_bytes())
        scene_sources = package / "Sources" / "SceneDocumentConsumer"
        scene_sources.mkdir(parents=True)
        # Keep this @main source out of main.swift. Swift 6.1 treats executable
        # targets with generated resource accessors differently when both are present.
        scene_sources.joinpath("SceneDocumentConsumer.swift").write_bytes(SCENE_PROBE_SOURCE.read_bytes())
        scene_sources.joinpath("scene-v1.json").write_bytes(SCENE_PROBE_FIXTURE.read_bytes())
        scene_sources.joinpath("mesh-9.json").write_bytes(SCENE_MESH_FIXTURE.read_bytes())

        package_manifest = f'''// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AegisCandidateConsumer",
    platforms: [.macOS("26.0")],
    dependencies: [
        .package(name: "aegis-engine", path: "candidate-engine")
    ],
    targets: [
        .executableTarget(
            name: "CleanRoomGame",
            dependencies: [.product(name: "AegisCore", package: "aegis-engine")]
        ),
        .executableTarget(
            name: "SceneDocumentConsumer",
            dependencies: [
                .product(name: "AegisCore", package: "aegis-engine"),
                .product(name: "AegisAssets", package: "aegis-engine"),
                .product(name: "AegisMetal", package: "aegis-engine")
            ],
            resources: [.copy("scene-v1.json"), .copy("mesh-9.json")]
        )
    ]
)
'''
        (package / "Package.swift").write_text(package_manifest, encoding="utf-8")

        environment = None
        if args.disable_swiftpm_sandbox:
            # Keep Clang module-cache writes inside the disposable candidate package.
            module_cache = package / "module-cache"
            module_cache.mkdir()
            environment = os.environ.copy()
            environment["CLANG_MODULE_CACHE_PATH"] = str(module_cache)
        report = run_target(package, "CleanRoomGame", args.disable_swiftpm_sandbox, environment)
        if report.get("schemaVersion") != 1 or report.get("status") != "completed" or report.get("goalReached") is not True:
            raise SystemExit(f"Candidate-checkout consumer route did not reach its goal: {report}")
        print(
            "Candidate-checkout consumer route passed: "
            f"steps={report['steps']} driving={report['driving']} goalReached={report['goalReached']}"
        )
        scene_report = run_target(package, "SceneDocumentConsumer", args.disable_swiftpm_sandbox, environment)
        if (scene_report.get("schemaVersion") != 2
                or scene_report.get("status") != "completed"
                or scene_report.get("viewCount") != 1
                or scene_report.get("instanceCount") != 1
                or scene_report.get("meshIdentifiers") != [9]
                or scene_report.get("renderMeshCount") != 1
                or scene_report.get("vertexCounts") != [3]):
            raise SystemExit(f"Candidate-checkout scene document did not load as expected: {scene_report}")
        render = scene_report.get("render")
        if not isinstance(render, dict) or not isinstance(render.get("available"), bool):
            raise SystemExit(f"Candidate-checkout scene document did not return a render report: {scene_report}")
        synthetic_world = scene_report.get("syntheticWorld")
        expected_centers = [0, 1, 2, 3, 50_000_000, 50_000_001, 999_999_998, 999_999_999]
        if (not isinstance(synthetic_world, dict)
                or synthetic_world.get("totalSegmentCount") != 1_000_000_000
                or synthetic_world.get("segmentLengthMeters") != 128
                or synthetic_world.get("worldExtentMeters") != 128_000_000_000
                or synthetic_world.get("visitedSegmentCenters") != expected_centers
                or synthetic_world.get("maximumActiveSectors") != 3
                or synthetic_world.get("maximumActiveInstances") != 3
                or not isinstance(synthetic_world.get("maximumSnapshotLogicalBytes"), int)
                or synthetic_world["maximumSnapshotLogicalBytes"] <= 0
                or not isinstance(synthetic_world.get("maximumActiveSourceBytes"), int)
                or not 0 < synthetic_world["maximumActiveSourceBytes"] <= 3 * 64 * 1_024
                or synthetic_world.get("activeSourceByteBudget") != 3 * 64 * 1_024
                or not isinstance(synthetic_world.get("maximumActiveLogicalBytes"), int)
                or not 0 < synthetic_world["maximumActiveLogicalBytes"] <= 3 * 1_024 * 1_024
                or synthetic_world.get("activeLogicalByteBudget") != 3 * 1_024 * 1_024
                or not isinstance(synthetic_world.get("sectorLoads"), int)
                or synthetic_world["sectorLoads"] != 12
                or not isinstance(synthetic_world.get("sectorUnloads"), int)
                or synthetic_world["sectorUnloads"] != synthetic_world["sectorLoads"]
                or synthetic_world.get("adjacentActiveSectorsVerified") is not True
                or synthetic_world.get("gameSelectedOriginsVerified") is not True):
            raise SystemExit(f"Candidate-checkout synthetic world consumer failed its active-window checks: {synthetic_world}")
        if args.require_metal and render.get("commandCompleted") is not True:
            raise SystemExit(f"Candidate-checkout Metal frame did not complete as required: {render}")
        if render.get("available"):
            if (render.get("commandCompleted") is not True
                    or render.get("width") != 320
                    or render.get("height") != 180
                    or render.get("submittedInstances") != 1
                    or render.get("drawCalls") != 1
                    or not isinstance(render.get("geometryPixelCount"), int)
                    or render["geometryPixelCount"] <= 0
                    or not isinstance(render.get("device"), str)
                    or not render["device"]
                    or not isinstance(render.get("imageChecksum"), str)
                    or re.fullmatch(r"[0-9a-f]{16}", render["imageChecksum"]) is None
                    or not isinstance(render.get("targetAllocatedBytes"), int)
                    or render["targetAllocatedBytes"] <= 0):
                raise SystemExit(f"Candidate-checkout Metal frame report is invalid: {render}")
        print(
            "Candidate-checkout scene document passed: "
            f"views={scene_report['viewCount']} instances={scene_report['instanceCount']} "
            f"meshIdentifiers={scene_report['meshIdentifiers']} "
            f"renderMeshes={scene_report['renderMeshCount']} vertexCounts={scene_report['vertexCounts']}"
        )
        print(
            "Candidate-checkout synthetic world passed: "
            f"segments={synthetic_world['totalSegmentCount']} "
            f"extentMeters={synthetic_world['worldExtentMeters']} "
            f"maxActive={synthetic_world['maximumActiveSectors']} "
            f"loads={synthetic_world['sectorLoads']} unloads={synthetic_world['sectorUnloads']} "
            f"activeSourceBytes={synthetic_world['maximumActiveSourceBytes']}/"
            f"{synthetic_world['activeSourceByteBudget']} "
            f"activeLogicalBytes={synthetic_world['maximumActiveLogicalBytes']}/"
            f"{synthetic_world['activeLogicalByteBudget']} "
            f"snapshotLogicalBytes={synthetic_world['maximumSnapshotLogicalBytes']}"
        )
        if render.get("available"):
            print(
                "Candidate-checkout Metal frame passed: "
                f"device={render['device']} extent={render['width']}x{render['height']} "
                f"instances={render['submittedInstances']} draws={render['drawCalls']} "
                f"geometryPixels={render['geometryPixelCount']} "
                f"targetBytes={render['targetAllocatedBytes']} checksum={render['imageChecksum']}"
            )
        else:
            print("Candidate-checkout Metal frame skipped: no Metal device is available")


if __name__ == "__main__":
    main()
