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
func runSceneEnvironmentReference(measureStages: Bool = false, measureLocalOcclusion: Bool = false) throws {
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
        func snapshot(count: Int, spot: Bool = false, haze: SceneAtmosphere? = nil,
                      blockers: [SceneSunBlocker] = []) throws -> RenderSceneSnapshot {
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
                      atmospheres: haze.map { [id(1): $0] } ?? [:], rain: nil, glazing: nil,
                      bouncePanels: [], sunBlockers: blockers) else { throw SceneEnvironmentReferenceError.fixture }
            return value
        }
        func render(_ snapshot: RenderSceneSnapshot, capture: Bool, cull: Bool = false,
                    profiler: SerialRenderPassProfiler? = nil) throws -> (Double, Double, [UInt8]?, Int) {
            let start = ProcessInfo.processInfo.systemUptime
            let frame = try renderer.beginFrame()
            defer { frame.abandon() }
            let statistics: SceneSnapshotRenderStatistics
            if let profiler {
                statistics = try renderer.encodeScheduled(snapshot: snapshot, viewIdentifier: id(1),
                    renderTargets: targets, frame: frame, profiler: profiler, cameraFrustumCullingEnabled: cull)
            } else {
                statistics = try renderer.encodeScheduled(snapshot: snapshot, viewIdentifier: id(1),
                    renderTargets: targets, pass: targets.makeRenderPassDescriptor(), frame: frame,
                    cameraFrustumCullingEnabled: cull)
            }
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
            return (cpu, (frame.gpuEndTime - frame.gpuStartTime) * 1000, pixels, statistics.submittedLocalLights)
        }
        func capture(_ value: RenderSceneSnapshot) throws -> [UInt8] {
            guard let pixels = try render(value, capture: true).2 else { throw SceneEnvironmentReferenceError.image("missing readback") }
            return pixels
        }
        if measureLocalOcclusion {
            func boxes(enabled: Bool) throws -> [SceneSunBlocker] {
                try (0..<16).map { index in
                    let y = 2.5 + Double(index) * 0.1
                    guard let low = WorldPosition(meters: [-5, y, -12]),
                          let high = WorldPosition(meters: [5, y + 0.05, 2]),
                          let box = SceneSunBlocker(minimum: low, maximum: high,
                                                    occludesLocalLights: enabled)
                    else { throw SceneEnvironmentReferenceError.fixture }
                    return box
                }
            }
            let disabled = try snapshot(count: 32, blockers: boxes(enabled: false))
            let enabled = try snapshot(count: 32, blockers: boxes(enabled: true))
            guard try capture(disabled) == capture(enabled) else {
                throw SceneEnvironmentReferenceError.image("boxes beyond the emitters changed pixels")
            }
            var off: [Double] = [], on: [Double] = []
            for iteration in 0..<35 {
                let order = iteration.isMultiple(of: 2) ? [disabled, enabled] : [enabled, disabled]
                for value in order {
                    let result = try render(value, capture: false)
                    guard result.3 == 32 else { throw SceneEnvironmentReferenceError.fixture }
                    if iteration >= 5 {
                        if value.sunBlockers.first?.occludesLocalLights == true { on.append(result.1) }
                        else { off.append(result.1) }
                    }
                }
            }
            guard let a = FrameStatistics(milliseconds: off), let b = FrameStatistics(milliseconds: on),
                  b.p95Milliseconds <= 33.34 else { throw SceneEnvironmentReferenceError.timing }
            print("local-occlusion offscreen=\(width)x\(height) lights=32 boxes=16 warmup=5 samples=30 gpu_ms_off_p50=\(a.medianMilliseconds) p95=\(a.p95Milliseconds) p99=\(a.p99Milliseconds) on_p50=\(b.medianMilliseconds) p95=\(b.p95Milliseconds) p99=\(b.p99Milliseconds) target_bytes=\(targets.allocatedByteCount) renderer_bytes=\(renderer.logicalResourceByteCount)")
            return
        }
        let dry = try capture(snapshot(count: 0))
        let point = try capture(snapshot(count: 1))
        let point32 = try capture(snapshot(count: 32))
        let spot = try capture(snapshot(count: 1, spot: true))
        let wetOnly = try capture(snapshot(count: 0, haze: wet))
        let storm = try capture(snapshot(count: 0, haze: atmosphere))
        let interior = try capture(snapshot(count: 0, haze: .neutral))
        guard Set([dry, point, point32, spot, wetOnly, storm]).count == 6, dry == interior else {
            throw SceneEnvironmentReferenceError.image("dry/point/point32/spot/wet/storm/interior pixel controls failed")
        }
        func digest(_ pixels: [UInt8]) -> String { SHA256.hash(data: Data(pixels)).map { String(format: "%02x", $0) }.joined() }
        print("Scene environment synthetic offscreen reference device=\(device.name) extent=\(width)x\(height) targets=\(targets.allocatedByteCount) renderer=\(renderer.logicalResourceByteCount)")
        print("Pixel controls dry=\(digest(dry)) point=\(digest(point)) spot=\(digest(spot)) wet=\(digest(wetOnly)) storm=\(digest(storm)) interior=\(digest(interior)) point32=\(digest(point32))")
        // Repeat a moving outdoor-to-shelter route from explicit per-camera state.
        // Each frozen checkpoint is rendered twice so motion is never compared across frames.
        guard let clearWeather = EnvironmentWeather(windXCentimetersPerSecond: 0, windZCentimetersPerSecond: 0,
                                                     rainPermille: 0, wetnessPermille: 0),
              let stormWeather = EnvironmentWeather(windXCentimetersPerSecond: 600, windZCentimetersPerSecond: 0,
                                                     rainPermille: 1000, wetnessPermille: 1000),
              let transition = EnvironmentTransition(startMillisecondOfDay: 43_200_000, durationMilliseconds: 1000,
                                                       from: clearWeather, to: stormWeather),
              let clearEndpoint = SceneAtmosphereProfile.Endpoint(dayHazeColor: [0.7, 0.8, 0.9],
                  nightHazeColor: [0.1, 0.12, 0.2], extinctionPerMeter: 0.01),
              let stormEndpoint = SceneAtmosphereProfile.Endpoint(dayHazeColor: [0.45, 0.5, 0.55],
                  nightHazeColor: [0.06, 0.08, 0.12], extinctionPerMeter: 0.08),
              let exposureConfig = SceneAtmosphereExposure.Configuration(exposureTimeConstantSeconds: 1,
                  wettingRatePerSecond: 0.5, dryingRatePerSecond: 0.1)
        else { throw SceneEnvironmentReferenceError.fixture }
        let weatherProfile = SceneAtmosphereProfile(clear: clearEndpoint, storm: stormEndpoint)
        let stormState = transition.sample(elapsedMilliseconds: 1000)
        var exposure = SceneAtmosphereExposure(configuration: exposureConfig)
        let checkpoints: [(Double, Float, Float, Bool, Double, Bool)] = [
            (0, 1, 1, false, 0, false), (0.3, 0.5, 0.25, false, 2, false),
            (0.6, 0, 1, true, 2, false), (-0.3, 0, 1, true, 0, true),
            (0, 1, 1, false, 0, true)
        ]
        // Explicit diagnostic output only. Keep the normal profile report byte-compatible.
        if ProcessInfo.processInfo.environment["AEGIS_CAPTURE_WEATHER"] == "1" {
            guard let damp = EnvironmentWeather(windXCentimetersPerSecond: 300,
                    windZCentimetersPerSecond: 0, rainPermille: 0, wetnessPermille: 1000),
                  let drying = EnvironmentTransition(startMillisecondOfDay: 43_200_000,
                    durationMilliseconds: 1000, from: clearWeather, to: damp)
            else { throw SceneEnvironmentReferenceError.fixture }
            var hashes = Set<String>()
            for (name, state) in [("dry", transition.sample(elapsedMilliseconds: 0)),
                                  ("wet", drying.sample(elapsedMilliseconds: 1000)), ("storm", stormState)] {
                guard let haze = weatherProfile.sample(state: state, outdoorExposure: 1,
                        daylight: state.daylightFraction),
                      let water = state.tideOffsetMeters(amplitude: 1)
                else { throw SceneEnvironmentReferenceError.fixture }
                let scene = try snapshot(count: 0, haze: haze)
                let pixels = try capture(scene)
                guard pixels == (try capture(scene)), hashes.insert(digest(pixels)).inserted else {
                    throw SceneEnvironmentReferenceError.image("weather replay or separation failed")
                }
                for _ in 0..<5 { _ = try render(scene, capture: false) }
                let timings = try (0..<30).map { _ in try render(scene, capture: false).1 }
                guard let stats = FrameStatistics(milliseconds: timings), stats.p95Milliseconds < 33.34
                else { throw SceneEnvironmentReferenceError.timing }
                print("weather=\(name) gpuP95MS=\(stats.p95Milliseconds) windXcm=\(state.weather.windXCentimetersPerSecond) tideM=\(water) rainPermille=\(state.weather.rainPermille) hash=\(digest(pixels)) bgra=\(Data(pixels).base64EncodedString())")
            }
        }
        var weatherImages: [[UInt8]] = []
        for (index, entry) in checkpoints.enumerated() {
            let (x, daylight, outdoorExposure, enclosed, elapsed, cut) = entry
            let state = index == 0 ? transition.sample(elapsedMilliseconds: 0) : stormState
            guard let sample = exposure.advance(profile: weatherProfile, state: state, outdoorExposure: outdoorExposure,
                    daylight: daylight, enclosed: enclosed, elapsedSeconds: elapsed, cut: cut),
                  let position = WorldPosition(meters: [x, 4, 2]),
                  let movingView = SceneRenderView(identifier: id(1),
                    previousCameraPose: SceneCameraPose(position: position, orientation: orientation),
                    currentCameraPose: SceneCameraPose(position: position, orientation: orientation),
                    projection: projection, worldOrigin: origin, maximumAxisOffsetMeters: 100, directionalLight: key),
                  let value = RenderSceneSnapshot(frameIdentifier: UInt64(index + 10), interpolationAlpha: 1,
                    views: [movingView], instances: [instance], budget: snapshotBudget,
                    localLights: nil, atmospheres: [id(1): sample.atmosphere])
            else { throw SceneEnvironmentReferenceError.fixture }
            guard !enclosed || sample.rainIntensity == 0,
                  !cut || sample.smoothedOutdoorExposure == (enclosed ? 0 : 1) else {
                throw SceneEnvironmentReferenceError.image("indoor rain or cut reset failed")
            }
            let first = try capture(value)
            guard first == (try capture(value)) else {
                throw SceneEnvironmentReferenceError.image("moving weather checkpoint changed between identical readbacks")
            }
            weatherImages.append(first)
        }
        guard Set(weatherImages).count == checkpoints.count else {
            throw SceneEnvironmentReferenceError.image("moving weather checkpoints did not produce distinct pixels")
        }
        print("Moving weather checkpoints=\(weatherImages.map(digest).joined(separator: ",")) indoorRain=0 cutReset=passed repeatReadback=exact")

        // Identical snapshot, geometry and targets for the culling comparison.
        // Far lights remain valid inputs but their finite range cannot reach the view.
        var comparedLights: [SceneLocalLight] = []
        for index in 0..<32 {
            let x = index < 8 ? Double(index) * 0.4 - 1.4 : 80.0
            guard let position = WorldPosition(meters: [x, 2, -5]),
                  let light = SceneLocalLight(identifier: id(UInt64(200 + index)), position: position,
                    linearColor: [1, 0.7, 0.35], intensity: 2, rangeMeters: 10) else {
                throw SceneEnvironmentReferenceError.fixture
            }
            comparedLights.append(light)
        }
        guard let comparedSet = SceneLocalLightSet(comparedLights),
              let compared = RenderSceneSnapshot(frameIdentifier: 100, interpolationAlpha: 1,
                views: [view], instances: [instance], budget: snapshotBudget, localLights: comparedSet)
        else { throw SceneEnvironmentReferenceError.fixture }
        let uncull = try render(compared, capture: true, cull: false)
        let culled = try render(compared, capture: true, cull: true)
        guard uncull.3 == 32, culled.3 == 8, let unculledPixels = uncull.2,
              let culledPixels = culled.2, unculledPixels == culledPixels else {
            throw SceneEnvironmentReferenceError.image("32-light culling changed output or selected an unexpected count")
        }
        print("Light culling readback=\(digest(culledPixels)) selected=32/8 byteIdentical=true")
        // Alternate first position within pairs so neither path always runs on a warmer device.
        var pairedCPU = [[Double](), [Double]()], pairedGPU = [[Double](), [Double]()]
        for pair in 0..<35 {
            let first = pair.isMultiple(of: 2)
            for enabled in [first, !first] {
                let sample = try render(compared, capture: false, cull: enabled)
                guard sample.3 == (enabled ? 8 : 32) else { throw SceneEnvironmentReferenceError.timing }
                if pair >= 5 {
                    pairedCPU[enabled ? 1 : 0].append(sample.0)
                    pairedGPU[enabled ? 1 : 0].append(sample.1)
                }
            }
        }
        for (index, label) in ["off", "on"].enumerated() {
            guard let c = FrameStatistics(milliseconds: pairedCPU[index]),
                  let g = FrameStatistics(milliseconds: pairedGPU[index]) else {
                throw SceneEnvironmentReferenceError.timing
            }
            print("lightCulling=\(label) lights=32 warmup=5 samples=30 cpu_ms_p50=\(c.medianMilliseconds) p95=\(c.p95Milliseconds) p99=\(c.p99Milliseconds) gpu_ms_p50=\(g.medianMilliseconds) p95=\(g.p95Milliseconds) p99=\(g.p99Milliseconds)")
        }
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
        guard measureStages else { return }
        // Collect counters only after the uninstrumented series. Readbacks
        // verify exact output separately and never enter timed distributions.
        let profiler: SerialRenderPassProfiler
        do { profiler = try SerialRenderPassProfiler(device: device, maximumPasses: 1) }
        catch SerialRenderPassProfiler.Failure.unsupported {
            print("scene.opaque stages=unsupported")
            return
        }
        for (count, expected) in [(0, dry), (32, point32)] {
            let value = try snapshot(count: count)
            let check = try render(value, capture: true, profiler: profiler)
            guard try profiler.readCompletedCommand().count == 1, check.2 == expected, check.3 == count
            else { throw SceneEnvironmentReferenceError.image("stage counters changed the opaque pass") }
            var vertex = [Double](), fragment = [Double](), command = [Double]()
            for index in 0..<35 {
                let measured = try render(value, capture: false, profiler: profiler)
                let times = try profiler.readCompletedCommand()
                guard times.count == 1, measured.3 == count, let v = times[0].vertexMilliseconds,
                      let f = times[0].fragmentMilliseconds, v > 0, f > 0
                else { throw SceneEnvironmentReferenceError.timing }
                if index >= 5 {
                    vertex.append(v)
                    fragment.append(f)
                    command.append(measured.1)
                }
            }
            func distribution(_ samples: [Double]) throws -> String {
                guard let s = FrameStatistics(milliseconds: samples) else { throw SceneEnvironmentReferenceError.timing }
                return "\(s.medianMilliseconds),\(s.p95Milliseconds),\(s.p99Milliseconds)"
            }
            print("scene.opaque lights=\(count) warmup=5 samples=30 pixel=\(digest(expected)) "
                  + "vertexMS=\(try distribution(vertex)) fragmentMS=\(try distribution(fragment)) "
                  + "commandMS=\(try distribution(command))")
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
