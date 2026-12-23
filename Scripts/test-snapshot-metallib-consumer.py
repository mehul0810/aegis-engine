#!/usr/bin/env python3
"""Stage and relocate the opt-in snapshot library in a pinned native consumer."""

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
SAMPLE_PREFIX = "Samples/PinnedScene"
ENGINE_URL = "https://github.com/mehul0810/aegis-engine.git"
LIBRARY = "SceneSnapshot.metallib"
MANIFEST = "SceneSnapshot.json"
RESOURCE_SUBDIRECTORY = "Geometry/Precompiled"
TERMINATION_GRACE_SECONDS = 0.2
MAX_SAMPLE_FILE_BYTES = 16 * 1024 * 1024
MAX_SAMPLE_TOTAL_BYTES = 64 * 1024 * 1024
CACHE_DIRECTORY_NAMES = {".build", ".swiftpm", "DerivedData", "Carthage", "node_modules"}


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


def committed_sample_entries(repository, revision):
    listing = run(
        ["git", "ls-tree", "-r", "-z", "--full-tree", revision, "--", SAMPLE_PREFIX],
        cwd=repository, timeout=60,
    ).stdout
    entries = []
    total_bytes = 0
    for record in listing.split("\0"):
        if not record:
            continue
        try:
            metadata, git_path = record.split("\t", 1)
            mode, kind, object_id = metadata.split()
            relative = Path(git_path).relative_to(SAMPLE_PREFIX)
        except (ValueError, OSError) as error:
            raise RuntimeError("Could not parse the committed PinnedScene tree safely") from error
        if kind != "blob" or mode not in {"100644", "100755"}:
            raise RuntimeError(f"Refusing non-regular or symlink PinnedScene entry: {git_path}")
        if relative.is_absolute() or not relative.parts or any(part in {".", ".."} for part in relative.parts):
            raise RuntimeError(f"Refusing unsafe committed PinnedScene path: {git_path}")
        if any(part in CACHE_DIRECTORY_NAMES for part in relative.parts):
            raise RuntimeError(f"Refusing committed build/cache input: {git_path}")
        size = int(run(["git", "cat-file", "-s", object_id], cwd=repository, timeout=60).stdout.strip())
        if size > MAX_SAMPLE_FILE_BYTES or total_bytes + size > MAX_SAMPLE_TOTAL_BYTES:
            raise RuntimeError(f"Committed PinnedScene input exceeds its bounded file budget: {git_path}")
        total_bytes += size
        entries.append((relative, mode, object_id, size))
    if not entries:
        raise RuntimeError("The requested base has no committed PinnedScene files")
    return entries, total_bytes


def copy_committed_sample(repository, revision, destination):
    if destination.exists() or destination.is_symlink():
        raise RuntimeError("PinnedScene destination already exists")
    entries, total_bytes = committed_sample_entries(repository, revision)
    destination.mkdir(parents=True, exist_ok=False)
    for relative, mode, object_id, expected_size in entries:
        result = subprocess.run(
            ["git", "cat-file", "blob", object_id], cwd=repository,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=60,
        )
        if result.returncode != 0 or len(result.stdout) != expected_size:
            raise RuntimeError(f"Could not read committed PinnedScene blob {object_id}")
        target = destination.joinpath(*relative.parts)
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(result.stdout)
        if mode == "100755":
            target.chmod(0o755)
    return len(entries), total_bytes


def initialize_fixture_git(repository):
    run(["git", "init", "--quiet"], cwd=repository, timeout=60)
    for key, value in (
        ("user.name", "PinnedScene fixture"),
        ("user.email", "pinnedscene-fixture@example.invalid"),
        ("core.hooksPath", "/dev/null"),
        ("commit.gpgSign", "false"),
    ):
        run(["git", "config", key, value], cwd=repository, timeout=60)


def test_committed_sample_staging():
    with tempfile.TemporaryDirectory(prefix="aegis-pinned-scene-dirty-fixture-") as temporary:
        workspace = Path(temporary)
        repository = workspace / "fixture-repository"
        sample = repository / SAMPLE_PREFIX
        sample.mkdir(parents=True)
        original_manifest = b"committed package manifest\n"
        original_source = b"committed synthetic consumer source\n"
        (sample / "Package.swift").write_bytes(original_manifest)
        source_path = sample / "Sources/PinnedScene/main.swift"
        source_path.parent.mkdir(parents=True)
        source_path.write_bytes(original_source)
        initialize_fixture_git(repository)
        run(["git", "add", SAMPLE_PREFIX], cwd=repository, timeout=60)
        run(["git", "commit", "--quiet", "-m", "committed fixture"], cwd=repository, timeout=60)
        revision = run(["git", "rev-parse", "HEAD"], cwd=repository, timeout=60).stdout.strip()

        (sample / "Package.swift").write_bytes(b"dirty local manifest\n")
        source_path.write_bytes(b"dirty local main.swift\n")
        cache = sample / ".build/oversized-cache.bin"
        cache.parent.mkdir()
        with cache.open("wb") as handle:
            handle.seek(65 * 1024 * 1024 - 1)
            handle.write(b"x")
        (sample / "untracked-fixture.bin").write_bytes(b"untracked dirty input")
        local_link = sample / ".swiftpm"
        local_link.symlink_to(cache.parent, target_is_directory=True)

        staged = workspace / "staged-consumer"
        copied_count, copied_bytes = copy_committed_sample(repository, revision, staged)
        if ((staged / "Package.swift").read_bytes() != original_manifest
                or (staged / "Sources/PinnedScene/main.swift").read_bytes() != original_source
                or (staged / ".build").exists() or (staged / ".swiftpm").exists()
                or (staged / "untracked-fixture.bin").exists()
                or cache.stat().st_size != 65 * 1024 * 1024):
            raise RuntimeError("Committed PinnedScene staging included dirty files or omitted committed bytes")

        tracked_cache = sample / ".build/tracked-cache.bin"
        tracked_cache.write_bytes(b"committed cache input")
        run(["git", "add", "--force", SAMPLE_PREFIX + "/.build/tracked-cache.bin"],
            cwd=repository, timeout=60)
        run(["git", "commit", "--quiet", "-m", "committed cache fixture"],
            cwd=repository, timeout=60)
        cache_revision = run(["git", "rev-parse", "HEAD"], cwd=repository, timeout=60).stdout.strip()
        rejected_cache_destination = workspace / "cache-consumer"
        try:
            copy_committed_sample(repository, cache_revision, rejected_cache_destination)
        except RuntimeError as error:
            if "Refusing committed build/cache input" not in str(error):
                raise
        else:
            raise RuntimeError("Committed PinnedScene cache directory was not rejected")
        if rejected_cache_destination.exists():
            raise RuntimeError("Rejected PinnedScene cache input left a partial destination")

        symlink_repository = workspace / "symlink-fixture-repository"
        symlink_sample = symlink_repository / SAMPLE_PREFIX
        symlink_sample.mkdir(parents=True)
        (symlink_sample / "Package.swift").write_text("committed fixture manifest\n")
        symlink_source = symlink_sample / "Sources/PinnedScene/main.swift"
        symlink_source.parent.mkdir(parents=True)
        symlink_source.write_text("committed fixture source\n")
        initialize_fixture_git(symlink_repository)
        run(["git", "add", SAMPLE_PREFIX], cwd=symlink_repository, timeout=60)
        run(["git", "commit", "--quiet", "-m", "symlink base fixture"],
            cwd=symlink_repository, timeout=60)
        committed_link = symlink_sample / "Sources/PinnedScene/CommittedLink"
        committed_link.symlink_to(symlink_source)
        run(["git", "add", SAMPLE_PREFIX + "/Sources/PinnedScene/CommittedLink"],
            cwd=symlink_repository, timeout=60)
        run(["git", "commit", "--quiet", "-m", "committed symlink fixture"],
            cwd=symlink_repository, timeout=60)
        symlink_revision = run(["git", "rev-parse", "HEAD"],
                               cwd=symlink_repository, timeout=60).stdout.strip()
        rejected_destination = workspace / "symlink-consumer"
        try:
            copy_committed_sample(symlink_repository, symlink_revision, rejected_destination)
        except RuntimeError as error:
            if "non-regular or symlink PinnedScene entry" not in str(error):
                raise
        else:
            raise RuntimeError("Committed PinnedScene symlink was not rejected")
        if rejected_destination.exists():
            raise RuntimeError("Rejected PinnedScene input left a partial destination")
        print(
            "Committed PinnedScene staging regression passed: "
            f"{copied_count} files/{copied_bytes} bytes; ignored dirty manifest/source, untracked files, "
            "a 65 MiB sparse .build cache and local symlink; rejected committed cache and symlink inputs."
        )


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
    let emissivePixels: Int?
    let rendererConstructionMilliseconds: Double?
    let repeatConstructionMilliseconds: Double?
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
                                             emissivePixels: nil,
                                             rendererConstructionMilliseconds: nil, repeatConstructionMilliseconds: nil, rendererSelection: nil)
    }
    let vertices = [
        SceneMesh.Vertex(position: [-1, -1, 0], normal: [0, 0, 1]),
        SceneMesh.Vertex(position: [1, -1, 0], normal: [0, 0, 1]),
        SceneMesh.Vertex(position: [1, 1, 0], normal: [0, 0, 1]),
        SceneMesh.Vertex(position: [-1, 1, 0], normal: [0, 0, 1]),
    ]
    guard let mesh = SceneMesh(vertices: vertices, indices: [0, 1, 2, 0, 2, 3],
                               linearColor: [0.01, 0.01, 0.01], emissiveFactor: [0, 0.5, 0]),
          let meshIdentifier = SceneRenderIdentifier(rawValue: 1),
          let viewIdentifier = SceneRenderIdentifier(rawValue: 2),
          let instanceIdentifier = SceneRenderIdentifier(rawValue: 3),
          let entityIdentifier = SceneRenderIdentifier(rawValue: 4) else {
        throw SceneError("Could not build the synthetic snapshot mesh")
    }
    let meshes = [SceneRenderMesh(identifier: meshIdentifier, mesh: mesh)]
    if expected != "bundled" {
        do {
            _ = try SceneSnapshotRenderer(device: device, color: .bgra8Unorm_srgb, meshes: meshes,
                                          requiredShaderLibraryBundle: .module)
            throw SceneError("Invalid release artifact was accepted")
        } catch SceneSnapshotRendererError.resourceAllocation {}
    }
    func makeRenderer() throws -> SceneSnapshotRenderer {
        if mode == "staged" && expected == "bundled" {
            return try SceneSnapshotRenderer(device: device, color: .bgra8Unorm_srgb, meshes: meshes,
                                             requiredShaderLibraryBundle: .module)
        }
        return try SceneSnapshotRenderer(device: device, color: .bgra8Unorm_srgb, meshes: meshes,
            shaderLibraryMode: mode == "source" ? .source : .bundledWithSourceFallback,
            shaderLibraryBundle: .module)
    }
    let start = DispatchTime.now().uptimeNanoseconds
    let renderer = try makeRenderer()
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
    var emissivePixels = 0
    for offset in stride(from: 0, to: data.count, by: 4) {
        if data[offset] > 12 || data[offset + 1] > 12 || data[offset + 2] > 12 {
            coloredPixels += 1
        }
        if data[offset + 1] > data[offset] + 12 && data[offset + 1] > data[offset + 2] + 12 {
            emissivePixels += 1
        }
    }
    guard coloredPixels > 0, emissivePixels > 0 else {
        throw SceneError("Synthetic emissive snapshot produced no green pixels")
    }
    let repeatStart = DispatchTime.now().uptimeNanoseconds
    let repeated = try makeRenderer()
    let repeatMS = Double(DispatchTime.now().uptimeNanoseconds - repeatStart) / 1_000_000
    guard repeated.shaderLibrarySelection == renderer.shaderLibrarySelection else {
        throw SceneError("Recreated renderer changed library selection")
    }
    try data.write(to: URL(fileURLWithPath: outputPath), options: .atomic)
    return SnapshotLibraryConsumerReport(expected: expected, mode: mode,
                                         libraryFound: libraryFound, manifestFound: manifestFound,
                                         metalDeviceAvailable: true, deviceName: device.name,
                                         coloredPixels: coloredPixels, emissivePixels: emissivePixels,
                                         rendererConstructionMilliseconds: constructionMilliseconds,
                                         repeatConstructionMilliseconds: repeatMS,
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
    parser.add_argument("--base-revision", required=True,
                        help="exact main commit verified by the caller and used for predecessor files")
    parser.add_argument("--timeout", type=int, default=900, help="SwiftPM resolve/build deadline in seconds")
    parser.add_argument("--repetitions", type=int, default=3, help="paired source/staged readback repetitions")
    args = parser.parse_args()
    if not re.fullmatch(r"[0-9a-f]{40}", args.engine_revision):
        parser.error("--engine-revision must be a full 40-character lowercase SHA")
    if not re.fullmatch(r"[0-9a-f]{40}", args.base_revision):
        parser.error("--base-revision must be a full 40-character lowercase SHA")
    if args.timeout <= 0:
        parser.error("--timeout must be positive")
    if args.repetitions < 1 or args.repetitions > 10:
        parser.error("--repetitions must be between 1 and 10")

    tracked_main_ancestor = run(
        ["git", "merge-base", args.base_revision, "origin/main"], cwd=ROOT, timeout=60
    ).stdout.strip()
    if tracked_main_ancestor != args.base_revision:
        raise RuntimeError("The supplied base is not reachable from the checkout's locally tracked origin/main")
    engine_ancestor = run(
        ["git", "merge-base", args.engine_revision, args.base_revision], cwd=ROOT, timeout=60
    ).stdout.strip()
    if engine_ancestor != args.base_revision:
        raise RuntimeError("The supplied base is not an ancestor of the tested engine revision")

    test_committed_sample_staging()
    with tempfile.TemporaryDirectory(prefix="aegis-snapshot-consumer-") as temporary:
        workspace = Path(temporary)
        artifact = workspace / "artifact"
        run([sys.executable, str(ROOT / "Scripts/snapshot-metallib.py"), "build", str(artifact)],
            cwd=ROOT, timeout=args.timeout)
        library_pin = read_library_pin()
        run([sys.executable, str(ROOT / "Scripts/snapshot-metallib.py"), "verify", str(artifact),
             "--expected-sha256", library_pin], cwd=ROOT, timeout=60)

        consumer = workspace / "consumer"
        copied_count, copied_bytes = copy_committed_sample(ROOT, args.base_revision, consumer)
        print(
            f"Staged {copied_count} committed predecessor files ({copied_bytes} bytes) "
            f"from base {args.base_revision}; working-tree files were not read"
        )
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

        run(["swift", "build", "-c", "release", "--jobs", "2"], cwd=consumer, timeout=args.timeout)
        binary_path = Path(run(["swift", "build", "-c", "release", "--show-bin-path"], cwd=consumer,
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
                        "stagedRendererConstructionMilliseconds": [],
                        "sourceRepeatConstructionMilliseconds": [],
                        "stagedRepeatConstructionMilliseconds": []}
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
                    if report["emissivePixels"] <= 0:
                        raise RuntimeError(f"Synthetic renderer emitted no emissive pixels: {report}")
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
                    measurements[f"{mode}RepeatConstructionMilliseconds"].append(
                        report["repeatConstructionMilliseconds"])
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
                if report["emissivePixels"] <= 0:
                    raise RuntimeError(f"Fallback renderer emitted no emissive pixels: {report}")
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
                name: {"samples": values, "median": statistics.median(values),
                       "p95": sorted(values)[(95 * len(values) - 1) // 100],
                       "spread": max(values) - min(values)}
                for name, values in measurements.items()
            }
            print(json.dumps({
                "device": device_name,
                "resolution": "64x64 BGRA8 sRGB",
                "readbackSHA256": hashlib.sha256(baseline_pixels).hexdigest(),
                "configuration": "release",
                "engineRevision": args.engine_revision,
                "baseRevision": args.base_revision,
                "pairedRepetitions": args.repetitions,
                "timing": timing,
                "timingNote": "Process-to-readback includes launch, device selection, renderer construction, one frame, a second renderer construction, and termination; Metal driver caches may persist.",
            }, sort_keys=True))
        elif baseline_pixels is None:
            print("No Metal device was available; renderer selection, frame parity, and timing remain open.")

        print("No generated metallib or modified sample package was written into the checkout.")


if __name__ == "__main__":
    main()
