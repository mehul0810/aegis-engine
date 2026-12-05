#!/usr/bin/env python3
"""Stage and relocate the opt-in ABI 3 library in a pinned native consumer."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import signal
import statistics
import subprocess
import sys
import tempfile
import time


ROOT = Path(__file__).resolve().parents[1]
SAMPLE = ROOT / "Samples/PinnedScene"
ENGINE_URL = "https://github.com/mehul0810/aegis-engine.git"
LIBRARY = "SceneSnapshot.metallib"
MANIFEST = "SceneSnapshot.json"
RESOURCE_SUBDIRECTORY = "Geometry/Precompiled"
TERMINATION_GRACE_SECONDS = 0.2


def stop_process_group(process):
    try:
        os.killpg(process.pid, signal.SIGTERM)
    except ProcessLookupError:
        pass
    time.sleep(TERMINATION_GRACE_SECONDS)
    try:
        os.killpg(process.pid, signal.SIGKILL)
    except (ProcessLookupError, PermissionError):
        pass
    process.wait()


def run(arguments, *, cwd, timeout, expect_success=True):
    process = subprocess.Popen(
        arguments, cwd=cwd, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        start_new_session=True,
    )
    try:
        stdout, stderr = process.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        stop_process_group(process)
        stdout, stderr = process.communicate()
        raise RuntimeError(
            f"command timed out after {timeout}s: {arguments!r}\n"
            f"stdout:\n{stdout}\nstderr:\n{stderr}"
        )
    except KeyboardInterrupt:
        stop_process_group(process)
        process.communicate()
        raise
    completed = subprocess.CompletedProcess(arguments, process.returncode, stdout, stderr)
    if expect_success and completed.returncode != 0:
        raise RuntimeError(
            f"command failed ({completed.returncode}): {arguments!r}\n"
            f"stdout:\n{completed.stdout}\nstderr:\n{completed.stderr}"
        )
    if not expect_success and completed.returncode == 0:
        raise RuntimeError(f"command unexpectedly succeeded: {arguments!r}\n{completed.stdout}")
    return completed


def run_measured(arguments, *, cwd, timeout):
    started = time.perf_counter()
    completed = run(arguments, cwd=cwd, timeout=timeout)
    return completed, (time.perf_counter() - started) * 1000


def package_pin(package_path):
    manifest = package_path.read_text()
    matches = re.findall(
        r'\.package\(url:\s*"([^"]+)"\s*,\s*revision:\s*"([0-9a-f]{40})"\)', manifest
    )
    if len(matches) != 1 or matches[0][0] != ENGINE_URL:
        raise RuntimeError("PinnedScene must contain one exact AEGIS GitHub dependency")
    pins = json.loads((package_path.parent / "Package.resolved").read_text()).get("pins", [])
    if len(pins) != 1:
        raise RuntimeError("PinnedScene predecessor lockfile must contain exactly one package")
    pin = pins[0]
    revision = pin.get("state", {}).get("revision")
    identity = pin.get("identity")
    if (pin.get("location") != ENGINE_URL or identity != "aegis-engine"
            or revision != matches[0][1]):
        raise RuntimeError("PinnedScene Package.swift and Package.resolved do not agree")
    return matches[0][1]


def configure_consumer(consumer, revision):
    package_path = consumer / "Package.swift"
    original_revision = package_pin(package_path)
    manifest = package_path.read_text()
    manifest = manifest.replace(f'revision: "{original_revision}"', f'revision: "{revision}"', 1)
    resources = 'resources: [.copy("Fixtures")]'
    if resources not in manifest:
        raise RuntimeError("PinnedScene resource declaration changed; refusing to patch the consumer copy")
    manifest = manifest.replace(
        resources,
        'resources: [.copy("Fixtures"), .copy("Geometry")]',
        1,
    )
    package_path.write_text(manifest)

    main_path = consumer / "Sources/PinnedScene/main.swift"
    source = main_path.read_text()
    if "import Metal\n" not in source:
        source = source.replace("import Foundation\n", "import Foundation\nimport Metal\n", 1)
    check_code = r'''
private struct SnapshotLibraryConsumerReport: Encodable {
    let expected: String
    let mode: String
    let libraryFound: Bool
    let manifestFound: Bool
    let metalDeviceAvailable: Bool
    let deviceName: String?
    let coloredPixels: Int?
    let rendererConstructionMilliseconds: Double?
    let rendererSelection: String?
}

private func snapshotLibraryConsumerCheck(expected: String, mode: String,
                                          outputPath: String) throws -> SnapshotLibraryConsumerReport {
    guard ["bundled", "missing", "manifest-missing", "mismatch", "abi-mismatch"].contains(expected),
          ["source", "staged"].contains(mode) else {
        throw SceneError("Unknown snapshot library check state")
    }
    let libraryURL = Bundle.module.url(forResource: "SceneSnapshot", withExtension: "metallib",
                                       subdirectory: "Geometry/Precompiled")
    let manifestURL = Bundle.module.url(forResource: "SceneSnapshot", withExtension: "json",
                                        subdirectory: "Geometry/Precompiled")
    let libraryFound = libraryURL != nil
    let manifestFound = manifestURL != nil
    let expectedLibraryFound = expected != "missing"
    let expectedManifestFound = expected != "manifest-missing"
    guard libraryFound == expectedLibraryFound, manifestFound == expectedManifestFound else {
        throw SceneError("Consumer resource bundle did not expose the requested artifact state")
    }
    guard let device = MTLCreateSystemDefaultDevice() else {
        return SnapshotLibraryConsumerReport(expected: expected, mode: mode,
                                             libraryFound: libraryFound, manifestFound: manifestFound,
                                             metalDeviceAvailable: false, deviceName: nil, coloredPixels: nil,
                                             rendererConstructionMilliseconds: nil, rendererSelection: nil)
    }
    let vertices = [
        SceneMesh.Vertex(position: [-1, -1, 0], normal: [0, 0, 1]),
        SceneMesh.Vertex(position: [1, -1, 0], normal: [0, 0, 1]),
        SceneMesh.Vertex(position: [1, 1, 0], normal: [0, 0, 1]),
        SceneMesh.Vertex(position: [-1, 1, 0], normal: [0, 0, 1]),
    ]
    guard let mesh = SceneMesh(vertices: vertices, indices: [0, 1, 2, 0, 2, 3],
                               linearColor: [0.95, 0.05, 0.03]),
          let meshIdentifier = SceneRenderIdentifier(rawValue: 1),
          let viewIdentifier = SceneRenderIdentifier(rawValue: 2),
          let instanceIdentifier = SceneRenderIdentifier(rawValue: 3),
          let entityIdentifier = SceneRenderIdentifier(rawValue: 4) else {
        throw SceneError("Could not build the synthetic snapshot mesh")
    }
    let start = DispatchTime.now().uptimeNanoseconds
    let renderer = try SceneSnapshotRenderer(
        device: device, color: .bgra8Unorm_srgb,
        meshes: [SceneRenderMesh(identifier: meshIdentifier, mesh: mesh)],
        shaderLibraryMode: mode == "source" ? .source : .bundledWithSourceFallback,
        shaderLibraryBundle: .module
    )
    let constructionMilliseconds = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
    let selection: String
    if mode == "source", renderer.shaderLibrarySelection == .source {
        selection = "source"
    } else if renderer.shaderLibrarySelection == .bundled {
        selection = "bundled"
    } else if renderer.shaderLibrarySelection == .sourceFallback(.libraryMissing) {
        selection = "missing"
    } else if renderer.shaderLibrarySelection == .sourceFallback(.manifestMissing) {
        selection = "manifest-missing"
    } else if renderer.shaderLibrarySelection == .sourceFallback(.digestMismatch) {
        selection = "mismatch"
    } else if renderer.shaderLibrarySelection == .sourceFallback(.incompatibleArtifact) {
        selection = "abi-mismatch"
    } else {
        selection = "unexpected"
    }
    let expectedSelection = mode == "source" ? "source" : expected
    guard selection == expectedSelection else {
        throw SceneError("Renderer selected \(selection) for requested mode/state \(mode)/\(expected)")
    }
    let origin = WorldPosition(meters: .zero)!
    let camera = SceneCameraPose(position: origin, orientation: .identity)
    let projection = ScenePerspectiveProjection(verticalFieldOfViewRadians: Float.pi / 3,
                                                aspectRatio: 1, nearPlaneMeters: 0.1,
                                                farPlaneMeters: 100)!
    let view = SceneRenderView(identifier: viewIdentifier, previousCameraPose: camera,
                               currentCameraPose: camera, projection: projection,
                               worldOrigin: origin, maximumAxisOffsetMeters: 1000)!
    let position = WorldPosition(meters: [0, 0, -5])!
    let pose = SceneRenderPose(position: position, orientation: .identity)!
    let instance = SceneRenderInstance(identifier: instanceIdentifier, entityIdentifier: entityIdentifier,
                                       meshIdentifier: meshIdentifier, previousPose: pose,
                                       currentPose: pose)
    let snapshot = RenderSceneSnapshot(
        frameIdentifier: 1, interpolationAlpha: 0, views: [view], instances: [instance],
        budget: SceneRenderSnapshotBudget(maximumViews: 1, maximumInstances: 1,
                                           maximumLogicalBytes: 4096)!
    )!
    let size = 64
    let rowBytes = size * 4
    let colorDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb,
                                                                   width: size, height: size,
                                                                   mipmapped: false)
    colorDescriptor.storageMode = .private
    colorDescriptor.usage = .renderTarget
    let depthDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float,
                                                                   width: size, height: size,
                                                                   mipmapped: false)
    depthDescriptor.storageMode = .private
    depthDescriptor.usage = .renderTarget
    guard let color = device.makeTexture(descriptor: colorDescriptor),
          let depth = device.makeTexture(descriptor: depthDescriptor),
          let readback = device.makeBuffer(length: rowBytes * size, options: .storageModeShared) else {
        throw SceneError("Could not allocate synthetic snapshot readback resources")
    }
    let pass = MTLRenderPassDescriptor()
    pass.colorAttachments[0].texture = color
    pass.colorAttachments[0].loadAction = .clear
    pass.colorAttachments[0].storeAction = .store
    pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)
    pass.depthAttachment.texture = depth
    pass.depthAttachment.loadAction = .clear
    pass.depthAttachment.storeAction = .dontCare
    pass.depthAttachment.clearDepth = 1
    let frame = try renderer.beginFrame()
    _ = try renderer.encode(snapshot: snapshot, viewIdentifier: viewIdentifier, pass: pass, frame: frame)
    try frame.withBlitCommandEncoder { blit in
        blit.copy(from: color, sourceSlice: 0, sourceLevel: 0,
                  sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: size, height: size, depth: 1),
                  to: readback, destinationOffset: 0,
                  destinationBytesPerRow: rowBytes, destinationBytesPerImage: rowBytes * size)
    }
    try frame.submit()
    try frame.waitUntilCompleted()
    guard frame.status == .completed else { throw SceneError("Synthetic snapshot frame did not complete") }
    let data = Data(bytes: readback.contents(), count: rowBytes * size)
    var coloredPixels = 0
    for offset in stride(from: 0, to: data.count, by: 4) {
        if data[offset] > 12 || data[offset + 1] > 12 || data[offset + 2] > 12 {
            coloredPixels += 1
        }
    }
    guard coloredPixels > 0 else { throw SceneError("Synthetic camera and mesh produced no colored pixels") }
    try data.write(to: URL(fileURLWithPath: outputPath), options: .atomic)
    return SnapshotLibraryConsumerReport(expected: expected, mode: mode,
                                         libraryFound: libraryFound, manifestFound: manifestFound,
                                         metalDeviceAvailable: true, deviceName: device.name,
                                         coloredPixels: coloredPixels,
                                         rendererConstructionMilliseconds: constructionMilliseconds,
                                         rendererSelection: selection)
}
'''
    anchor = "do {\n    let args = Array(CommandLine.arguments.dropFirst())"
    if anchor not in source:
        raise RuntimeError("PinnedScene command entry changed; refusing to patch the consumer copy")
    source = source.replace(anchor, check_code + "\n" + anchor, 1)
    guard = '|| args == ["--overlay-layout-check"] else {'
    if guard not in source:
        raise RuntimeError("PinnedScene argument guard changed; refusing to patch the consumer copy")
    source = source.replace(
        guard,
        '|| args == ["--overlay-layout-check"] || (args.count == 4 && args[0] == "--snapshot-library-check") else {',
        1,
    )
    load_scene = "    let (table, snapshot, inspection) = try loadScene()"
    if load_scene not in source:
        raise RuntimeError("PinnedScene load entry changed; refusing to patch the consumer copy")
    source = source.replace(
        load_scene,
        '    if args.first == "--snapshot-library-check" {\n'
        '        try printJSON(try snapshotLibraryConsumerCheck(expected: args[1], mode: args[2], outputPath: args[3]))\n'
        '        exit(EXIT_SUCCESS)\n'
        '    }\n' + load_scene,
        1,
    )
    main_path.write_text(source)
    (consumer / "Sources/PinnedScene/Geometry").mkdir(parents=True, exist_ok=True)
    (consumer / "Sources/PinnedScene/Geometry/Street.metal").write_text(
        "// Consumer-owned decoy; fallback must load AegisMetal's module resource.\n"
    )
    return original_revision


def read_library_pin():
    source = (ROOT / "Sources/Render/SceneSnapshotShaderLibraryLoader.swift").read_text()
    match = re.search(r'static let librarySHA256 = "([0-9a-f]{64})"', source)
    if match is None:
        raise RuntimeError("Could not read the independent library digest from the loader")
    return match.group(1)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--engine-revision", required=True, help="exact remotely reachable AEGIS commit SHA")
    parser.add_argument("--timeout", type=int, default=900, help="SwiftPM resolve/build deadline in seconds")
    parser.add_argument("--repetitions", type=int, default=3, help="paired source/staged readback repetitions")
    args = parser.parse_args()
    if not re.fullmatch(r"[0-9a-f]{40}", args.engine_revision):
        parser.error("--engine-revision must be a full 40-character lowercase SHA")
    if args.timeout <= 0:
        parser.error("--timeout must be positive")
    if args.repetitions < 1 or args.repetitions > 10:
        parser.error("--repetitions must be between 1 and 10")

    with tempfile.TemporaryDirectory(prefix="aegis-snapshot-consumer-") as temporary:
        workspace = Path(temporary)
        artifact = workspace / "artifact"
        run([sys.executable, str(ROOT / "Scripts/snapshot-metallib.py"), "build", str(artifact)],
            cwd=ROOT, timeout=args.timeout)
        library_pin = read_library_pin()
        run([sys.executable, str(ROOT / "Scripts/snapshot-metallib.py"), "verify", str(artifact),
             "--expected-sha256", library_pin], cwd=ROOT, timeout=60)

        consumer = workspace / "consumer"
        shutil.copytree(SAMPLE, consumer)
        predecessor_revision = configure_consumer(consumer, args.engine_revision)
        print(f"Verified predecessor consumer pin: {ENGINE_URL}@{predecessor_revision}")
        precompiled = consumer / "Sources/PinnedScene/Geometry/Precompiled"
        precompiled.mkdir(parents=True)
        shutil.copy2(artifact / LIBRARY, precompiled / LIBRARY)
        shutil.copy2(artifact / MANIFEST, precompiled / MANIFEST)

        run(["swift", "package", "resolve"], cwd=consumer, timeout=args.timeout)
        resolved = json.loads((consumer / "Package.resolved").read_text()).get("pins", [])
        engine_pins = [pin for pin in resolved if pin.get("identity") == "aegis-engine"]
        if (len(engine_pins) != 1 or engine_pins[0].get("location") != ENGINE_URL
                or engine_pins[0].get("state", {}).get("revision") != args.engine_revision):
            identities = [
                (pin.get("identity"), pin.get("location"), pin.get("state", {}).get("revision"))
                for pin in resolved
            ]
            raise RuntimeError(
                f"Disposable consumer did not retain the exact AEGIS remote dependency identity: {identities}"
            )
        print(f"Resolved consumer pin: {ENGINE_URL}@{args.engine_revision}")

        run(["swift", "build", "--jobs", "2"], cwd=consumer, timeout=args.timeout)
        binary_path = Path(run(["swift", "build", "--show-bin-path"], cwd=consumer,
                               timeout=60).stdout.strip()).resolve()
        consumer_path = consumer.resolve()
        bundle_relative = (binary_path / "PinnedScene_PinnedScene.bundle").relative_to(consumer_path)
        executable_relative = (binary_path / "PinnedScene").relative_to(consumer_path)
        if not (consumer / bundle_relative).is_dir():
            raise RuntimeError("SwiftPM did not package the consumer-owned resource bundle")

        relocated = workspace / "relocated consumer"
        shutil.move(str(consumer), str(relocated))
        binary = relocated / executable_relative
        bundle = relocated / bundle_relative
        outside = workspace / "empty working directory"
        outside.mkdir()
        inspect = run([str(binary), "--inspect"], cwd=outside, timeout=60)
        print(f"Relocated consumer inspect passed: {inspect.stdout.strip()}")

        resource_root = bundle / "Contents/Resources"
        if not resource_root.is_dir():
            raise RuntimeError("Relocated SwiftPM resource bundle has no macOS Contents/Resources directory")
        decoy_path = resource_root / "Geometry/Street.metal"
        decoy = "// Consumer-owned decoy; fallback must load AegisMetal's module resource.\n"
        if not decoy_path.is_file() or decoy_path.read_text() != decoy:
            raise RuntimeError("Relocated consumer resource bundle lost its fallback ownership decoy")
        library_path = resource_root / RESOURCE_SUBDIRECTORY / LIBRARY
        manifest_path = resource_root / RESOURCE_SUBDIRECTORY / MANIFEST
        original_library = library_path.read_bytes()
        original_manifest = manifest_path.read_bytes()
        measurements = {"sourceProcessToReadbackMilliseconds": [],
                        "stagedProcessToReadbackMilliseconds": [],
                        "sourceRendererConstructionMilliseconds": [],
                        "stagedRendererConstructionMilliseconds": []}
        baseline_pixels = None
        device_available = None
        device_name = None
        for repetition in range(args.repetitions):
            order = ("source", "staged") if repetition % 2 == 0 else ("staged", "source")
            for mode in order:
                output = workspace / f"valid-{repetition}-{mode}.rgba"
                check, elapsed_ms = run_measured(
                    [str(binary), "--snapshot-library-check", "bundled", mode, str(output)],
                    cwd=outside, timeout=60)
                report = json.loads(check.stdout.strip().splitlines()[-1])
                if report["expected"] != "bundled" or report["mode"] != mode:
                    raise RuntimeError(f"Consumer did not report the requested valid path: {report}")
                if device_available is None:
                    device_available = report["metalDeviceAvailable"]
                    device_name = report["deviceName"]
                elif report["metalDeviceAvailable"] != device_available or report["deviceName"] != device_name:
                    raise RuntimeError("Consumer device identity changed between paired readbacks")
                if device_available:
                    if report["coloredPixels"] <= 0:
                        raise RuntimeError(f"Synthetic renderer emitted no visible pixels: {report}")
                    expected_selection = "source" if mode == "source" else "bundled"
                    if report["rendererSelection"] != expected_selection:
                        raise RuntimeError(f"Valid consumer path selected incorrectly: {report}")
                    pixels = output.read_bytes()
                    if len(pixels) != 64 * 64 * 4:
                        raise RuntimeError(f"Unexpected deterministic frame length: {len(pixels)}")
                    if baseline_pixels is None:
                        baseline_pixels = pixels
                    elif pixels != baseline_pixels:
                        raise RuntimeError(f"Source/staged synthetic readbacks differ in repetition {repetition}")
                    measurements[f"{mode}RendererConstructionMilliseconds"].append(
                        report["rendererConstructionMilliseconds"])
                measurements[f"{mode}ProcessToReadbackMilliseconds"].append(elapsed_ms)
            if device_available:
                print(f"Exact 64x64 source/staged readback parity passed: repetition {repetition + 1}")
            else:
                print(f"Metal unavailable; source/staged frame parity not checked: repetition {repetition + 1}")

        for state in ("missing", "manifest-missing", "mismatch", "abi-mismatch"):
            library_path.write_bytes(original_library)
            manifest_path.write_bytes(original_manifest)
            if state == "missing":
                library_path.unlink(missing_ok=True)
            elif state == "manifest-missing":
                manifest_path.unlink(missing_ok=True)
            elif state == "mismatch":
                changed = bytearray(original_library)
                changed[-1] ^= 1
                library_path.write_bytes(changed)
                manifest_path.write_bytes(original_manifest)
            else:
                manifest = json.loads(original_manifest)
                manifest["shaderABI"] -= 1
                manifest_path.write_text(json.dumps(manifest, sort_keys=True, indent=2) + "\n")
            output = workspace / f"fallback-{state}.rgba"
            check = run([str(binary), "--snapshot-library-check", state, "staged", str(output)],
                        cwd=outside, timeout=60)
            report = json.loads(check.stdout.strip().splitlines()[-1])
            expected_manifest = state != "manifest-missing"
            if report["expected"] != state or report["manifestFound"] != expected_manifest:
                raise RuntimeError(f"Consumer resource lookup failed in {state} state: {report}")
            if report["libraryFound"] != (state != "missing"):
                raise RuntimeError(f"Consumer library lookup failed in {state} state: {report}")
            if report["metalDeviceAvailable"]:
                if report["rendererSelection"] != state:
                    raise RuntimeError(f"Renderer selection failed in {state} state: {report}")
                if report["coloredPixels"] <= 0:
                    raise RuntimeError(f"Fallback renderer emitted no visible pixels: {report}")
                if output.read_bytes() != baseline_pixels:
                    raise RuntimeError(f"Source-owned fallback readback differed for {state}")
            else:
                print(f"Metal device unavailable; {state} renderer selection remains unverified")
            rejected = run([sys.executable, str(ROOT / "Scripts/snapshot-metallib.py"), "verify",
                            str(resource_root / RESOURCE_SUBDIRECTORY),
                            "--expected-sha256", library_pin],
                           cwd=ROOT, timeout=60, expect_success=False)
            expected_failure = {
                "missing": LIBRARY,
                "manifest-missing": MANIFEST,
                "mismatch": "independently pinned SHA-256",
                "abi-mismatch": "manifest mismatch: expected the canonical snapshot ABI",
            }[state]
            if expected_failure not in rejected.stderr:
                raise RuntimeError(
                    f"Offline verifier rejected {state} for the wrong reason: {rejected.stderr}"
                )
            print(f"Consumer resource state passed: {state}")

        if device_available:
            timing = {
                name: {"samples": values, "median": statistics.median(values)}
                for name, values in measurements.items()
            }
            print(json.dumps({
                "device": device_name,
                "resolution": "64x64 BGRA8 sRGB",
                "readbackSHA256": hashlib.sha256(baseline_pixels).hexdigest(),
                "pairedRepetitions": args.repetitions,
                "timing": timing,
                "timingNote": "Process-to-readback includes launch, device selection, renderer construction, one frame, and termination; Metal driver caches may persist.",
            }, sort_keys=True))
        elif baseline_pixels is None:
            print("No Metal device was available; renderer selection, frame parity, and timing remain open.")

        print("No generated metallib or modified sample package was written into the checkout.")


if __name__ == "__main__":
    main()
