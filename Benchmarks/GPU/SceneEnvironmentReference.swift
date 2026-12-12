import AegisCore
import AegisMetal
import CryptoKit
import Foundation
import Metal
import simd

private enum SceneEnvironmentReferenceError: Error {
    case fixture, device, allocation, command, image(String), timing, reservation
}

/// Windowless synthetic controls and timings. The CPU time ends at submission;
/// GPU time covers the command buffer. Neither measures presentation cadence.
func runSceneEnvironmentReference() throws {
    let width = 320, height = 180, rowBytes = 320 * 4
    let limit = 16 * 1024 * 1024
    guard let device = MTLCreateSystemDefaultDevice() else { throw SceneEnvironmentReferenceError.device }
    guard let limits = ResourceResidencyBudgetLimits(
        maximumDecodePeakEstimatedBytes: 0, maximumStagingEstimatedBytes: 0,
        maximumResidentEstimatedBytes: limit, maximumInFlightRetirementEstimatedBytes: 0,
        maximumTotalEstimatedBytes: limit, maximumTotalLogicalBytes: limit, maximumLiveLeaseCount: 2)
    else { throw SceneEnvironmentReferenceError.fixture }
    let shared = ResourceResidencyBudget(limits: limits)
    let targetBudget = try SceneSnapshotRenderTargetResidencyBudget(maximumByteCount: limit, sharedBudget: shared)

    func runFixture() throws {
        func id(_ value: UInt64) -> SceneRenderIdentifier { SceneRenderIdentifier(rawValue: value)! }
        guard let tileOrigin = WorldPosition(meters: [-4, 0, -10]),
              let tile = HeightfieldTile(origin: tileOrigin, cellsX: 16, cellsZ: 16,
                                         spacing: [0.5, 0.5], haloHeights: Array(repeating: 0, count: 19 * 19)),
              let material = SceneMesh.MetallicRoughness(metallic: 0, roughness: 0.7),
              let mesh = tile.mesh(linearColor: [0.5, 0.48, 0.4], metallicRoughness: material),
              let cameraPosition = WorldPosition(meters: [0, 4, 2]),
              let origin = WorldPosition(meters: .zero),
              let orientation = SceneRenderOrientation(xyzw: [-sin(0.25), 0, 0, cos(0.25)]),
              let projection = ScenePerspectiveProjection(verticalFieldOfViewRadians: .pi / 3,
                  aspectRatio: Float(width) / Float(height), nearPlaneMeters: 0.1, farPlaneMeters: 100),
              let key = SceneRenderDirectionalLight(directionTowardLight: [0, 1, 0],
                                                     linearColor: [1, 1, 1], intensity: 0.4),
              let instancePose = SceneRenderPose(position: tileOrigin, orientation: .identity, scale: [1, 1, 1]),
              let snapshotBudget = SceneRenderSnapshotBudget(maximumViews: 1, maximumInstances: 1,
                  maximumLogicalBytes: SceneRenderSnapshotBudget.maximumLogicalElementBytes),
              let atmosphere = SceneAtmosphere(linearHazeColor: [0.7, 0.75, 0.8],
                                                extinctionPerMeter: 0.08, wetness: 0.8),
              let wet = SceneAtmosphere(linearHazeColor: .zero, extinctionPerMeter: 0, wetness: 0.8),
              let rendererBudget = SceneSnapshotRendererBudget(maximumMeshes: 1, maximumInstances: 1,
                                                                maximumResourceBytes: limit),
              let spotlight = SceneSpotCone(direction: [0, -1, 0], innerCosine: 0.98, outerCosine: 0.9),
              let readback = device.makeBuffer(length: rowBytes * height, options: .storageModeShared)
        else { throw SceneEnvironmentReferenceError.fixture }
        let camera = SceneCameraPose(position: cameraPosition, orientation: orientation)
        guard let view = SceneRenderView(identifier: id(1), previousCameraPose: camera, currentCameraPose: camera,
            projection: projection, worldOrigin: origin, maximumAxisOffsetMeters: 100, directionalLight: key)
        else { throw SceneEnvironmentReferenceError.fixture }
        let instance = SceneRenderInstance(identifier: id(2), entityIdentifier: id(3), meshIdentifier: id(4),
                                           previousPose: instancePose, currentPose: instancePose)
        let renderer = try SceneSnapshotRenderer(device: device, color: .bgra8Unorm_srgb,
            meshes: [SceneRenderMesh(identifier: id(4), mesh: mesh)], budget: rendererBudget,
            sharedBudget: shared)
        let targets = try SceneSnapshotRenderTargetSet(device: device, colorPixelFormat: .bgra8Unorm_srgb,
            width: width, height: height, allocationBudgetBytes: limit, residencyBudget: targetBudget)
        guard targetBudget.reservedByteCount == targets.allocatedByteCount,
              shared.snapshot.liveLeaseCount == 2,
              shared.snapshot.resident.estimatedByteCount == targets.allocatedByteCount + renderer.logicalResourceByteCount else {
            throw SceneEnvironmentReferenceError.reservation
        }
        func snapshot(count: Int, spot: Bool = false, haze: SceneAtmosphere? = nil) throws -> RenderSceneSnapshot {
            var lights: [SceneLocalLight] = []
            for index in 0..<count {
                let x = Float(index % 8) * 0.45 - 1.5
                guard let position = WorldPosition(meters: [Double(x), 2, -5]),
                      let light = SceneLocalLight(identifier: id(UInt64(100 + index)), position: position,
                          linearColor: [1, 0.7, 0.35], intensity: 2, rangeMeters: 10,
                          spotCone: spot ? spotlight : nil) else { throw SceneEnvironmentReferenceError.fixture }
                lights.append(light)
            }
            guard let lightSet = SceneLocalLightSet(lights),
                  let value = RenderSceneSnapshot(frameIdentifier: 1, interpolationAlpha: 1, views: [view],
                      instances: [instance], budget: snapshotBudget, localLights: lightSet,
                      atmospheres: haze.map { [id(1): $0] } ?? [:]) else { throw SceneEnvironmentReferenceError.fixture }
            return value
        }
        func render(_ snapshot: RenderSceneSnapshot, capture: Bool) throws -> (Double, Double, [UInt8]?) {
            let start = ProcessInfo.processInfo.systemUptime
            let frame = try renderer.beginFrame()
            defer { frame.abandon() }
            _ = try renderer.encodeScheduled(snapshot: snapshot, viewIdentifier: id(1), renderTargets: targets,
                                              pass: targets.makeRenderPassDescriptor(), frame: frame)
            if capture {
                try frame.withBlitCommandEncoder { blit in
                    blit.copy(from: targets.colorTexture, sourceSlice: 0, sourceLevel: 0,
                              sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                              sourceSize: MTLSize(width: width, height: height, depth: 1),
                              to: readback, destinationOffset: 0, destinationBytesPerRow: rowBytes,
                              destinationBytesPerImage: rowBytes * height)
                }
            }
            try frame.submit()
            let cpu = (ProcessInfo.processInfo.systemUptime - start) * 1000
            try frame.waitUntilCompleted()
            guard frame.status == .completed, frame.gpuStartTime > 0, frame.gpuEndTime > frame.gpuStartTime
            else { throw SceneEnvironmentReferenceError.command }
            let pixels = capture ? Array(UnsafeBufferPointer(start: readback.contents().assumingMemoryBound(to: UInt8.self),
                                                              count: rowBytes * height)) : nil
            return (cpu, (frame.gpuEndTime - frame.gpuStartTime) * 1000, pixels)
        }
        func capture(_ value: RenderSceneSnapshot) throws -> [UInt8] {
            guard let pixels = try render(value, capture: true).2 else { throw SceneEnvironmentReferenceError.image("missing readback") }
            return pixels
        }
        let dry = try capture(snapshot(count: 0))
        let point = try capture(snapshot(count: 1))
        let spot = try capture(snapshot(count: 1, spot: true))
        let wetOnly = try capture(snapshot(count: 0, haze: wet))
        let storm = try capture(snapshot(count: 0, haze: atmosphere))
        let interior = try capture(snapshot(count: 0, haze: .neutral))
        guard Set([dry, point, spot, wetOnly, storm]).count == 5, dry == interior else {
            throw SceneEnvironmentReferenceError.image("dry/point/spot/wet/storm/interior pixel controls failed")
        }
        func digest(_ pixels: [UInt8]) -> String { SHA256.hash(data: Data(pixels)).map { String(format: "%02x", $0) }.joined() }
        print("Scene environment synthetic offscreen reference device=\(device.name) extent=\(width)x\(height) targets=\(targets.allocatedByteCount) renderer=\(renderer.logicalResourceByteCount)")
        print("Pixel controls dry=\(digest(dry)) point=\(digest(point)) spot=\(digest(spot)) wet=\(digest(wetOnly)) storm=\(digest(storm)) interior=\(digest(interior))")
        for (scenario, count, cone, haze) in [
            ("dry", 0, false, nil), ("point", 1, false, nil), ("point", 8, false, nil),
            ("point", 32, false, nil), ("spot", 1, true, nil), ("storm", 8, false, atmosphere)
        ] {
            let value = try snapshot(count: count, spot: cone, haze: haze)
            for _ in 0..<5 { _ = try render(value, capture: false) }
            var cpu: [Double] = [], gpu: [Double] = []
            for _ in 0..<30 {
                let sample = try render(value, capture: false)
                cpu.append(sample.0); gpu.append(sample.1)
            }
            guard let c = FrameStatistics(milliseconds: cpu), let g = FrameStatistics(milliseconds: gpu) else {
                throw SceneEnvironmentReferenceError.timing
            }
            print("scene=\(scenario) lights=\(count) warmup=5 samples=30 cpu_ms_p50=\(c.medianMilliseconds) p95=\(c.p95Milliseconds) p99=\(c.p99Milliseconds) gpu_ms_p50=\(g.medianMilliseconds) p95=\(g.p95Milliseconds) p99=\(g.p99Milliseconds)")
        }
    }
    try runFixture()
    // Metal resources can release asynchronously after command completion.
    let deadline = ProcessInfo.processInfo.systemUptime + 2
    while (targetBudget.reservedByteCount != 0 || shared.snapshot.liveLeaseCount != 0),
          ProcessInfo.processInfo.systemUptime < deadline { Thread.sleep(forTimeInterval: 0.001) }
    guard targetBudget.reservedByteCount == 0, shared.snapshot.liveLeaseCount == 0 else {
        throw SceneEnvironmentReferenceError.reservation
    }
    print("Target ledger peak=\(targetBudget.peakReservedByteCount) final=0; synthetic timings do not establish presented cadence or production performance.")
}
