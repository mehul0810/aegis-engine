import AegisCore
import AegisMetal
import Foundation
import Metal
import simd

private enum SceneSnapshotReferenceError: Error, CustomStringConvertible {
    case unavailable, invalidFixture, resource, command(String), image(String), statistics

    var description: String {
        switch self {
        case .unavailable: "A Metal device is required for the scene snapshot reference."
        case .invalidFixture: "The bounded scene snapshot reference fixture could not be built."
        case .resource: "Metal could not allocate the bounded scene snapshot reference resources."
        case let .command(message): "Scene snapshot reference command failed: \(message)"
        case let .image(message): "Scene snapshot reference image check failed: \(message)"
        case .statistics: "Scene snapshot reference did not produce finite timing samples."
        }
    }
}

private struct SceneSnapshotSample {
    let commandAndEncodeMilliseconds: Double
    let encodeMilliseconds: Double
    let wallMilliseconds: Double
    let gpuMilliseconds: Double
    let redStatistics: SceneSnapshotRenderStatistics
    let greenStatistics: SceneSnapshotRenderStatistics
    let pixels: [UInt8]?
}

/// A synthetic, offscreen measurement of bounded generic scene submission with per-view key lights.
/// It does not represent authored content, presentation cadence, or a shipping frame.
func runSceneSnapshotReference() throws {
    let width = 1280
    let height = 720
    let warmupCount = 10
    let sampleCount = 120
    let instanceTiers = [64, 256, 1024]
    guard let device = MTLCreateSystemDefaultDevice() else { throw SceneSnapshotReferenceError.unavailable }

    let rendererBudget = SceneSnapshotRendererBudget(maximumMeshes: 2, maximumInstances: instanceTiers.last!,
                                                     maximumResourceBytes: 2 * 1_024 * 1_024,
                                                     maximumDrawCalls: 2)!
    let renderer = try SceneSnapshotRenderer(
        device: device, color: .bgra8Unorm_srgb,
        meshes: [SceneRenderMesh(identifier: identifier(2), mesh: makeQuad(color: [0.03, 0.9, 0.06])),
                 SceneRenderMesh(identifier: identifier(7), mesh: makeQuad(color: [0.95, 0.04, 0.03]))],
        budget: rendererBudget
    )
    let cameraOrigin = WorldPosition(meters: .zero)!
    let projection = ScenePerspectiveProjection(verticalFieldOfViewRadians: Float.pi / 3,
                                                aspectRatio: Float(width) / Float(height),
                                                nearPlaneMeters: 0.1, farPlaneMeters: 100)!
    let redKey = SceneRenderDirectionalLight(directionTowardLight: [0, 0, 1],
                                            linearColor: [1, 0, 0], intensity: 3)!
    let greenKey = SceneRenderDirectionalLight(directionTowardLight: [0, 0, 1],
                                              linearColor: [0, 1, 0], intensity: 3)!
    let views = [
        makeView(1, cameraX: -0.05, origin: cameraOrigin, projection: projection,
                 directionalLight: redKey),
        makeView(2, cameraX: 0.05, origin: cameraOrigin, projection: projection,
                 directionalLight: greenKey)
    ]

    let colors = try makeTargetPair(device: device, format: .bgra8Unorm_srgb, width: width, height: height)
    let depths = try makeTargetPair(device: device, format: StreetRenderer.depthFormat, width: width, height: height)
    let pixelBytesPerView = width * height * 4
    guard let readback = device.makeBuffer(length: pixelBytesPerView * 2, options: .storageModeShared) else {
        throw SceneSnapshotReferenceError.resource
    }
    let passes = [makePass(color: colors[0], depth: depths[0]), makePass(color: colors[1], depth: depths[1])]
    let profile = RenderDeviceProfile(device: device)
    let targetAllocatedBytes = colors.reduce(0) { $0 + $1.allocatedSize }
        + depths.reduce(0) { $0 + $1.allocatedSize }

    print("Generic scene snapshot reference (offscreen, synthetic)")
    print("Device: \(device.name); OS: \(ProcessInfo.processInfo.operatingSystemVersionString)")
    print("Resolution: \(width)x\(height); views: 2; selected layers: 1 and 2; warmups: \(warmupCount); samples: \(sampleCount)")
    print("Per-view directional keys: red and green at relative intensity 3; shadows off")
    print("Renderer logical resource bytes: \(renderer.logicalResourceByteCount); color/depth target allocated bytes: \(targetAllocatedBytes)")
    print("Device working-set recommendation: \(profile.recommendedWorkingSetBytes) bytes")
    print("Instances | visible per view | draw calls per view | CPU command+encode p50/p95 ms | CPU encode p50/p95 ms | GPU p50/p95/p99 ms | serial wall p50/p95 ms")

    for (tierIndex, instanceCount) in instanceTiers.enumerated() {
        let snapshot = try makeSnapshot(frameIdentifier: UInt64(tierIndex + 1), instanceCount: instanceCount,
                                        views: views)
        let image = try submit(snapshot, renderer: renderer, colors: colors, depths: depths,
                              passes: passes, readback: readback, capturePixels: true,
                              width: width, height: height)
        guard let pixels = image.pixels,
              countDominantPixels(pixels, offset: 0, count: pixelBytesPerView, channel: 2) > 100,
              countDominantPixels(pixels, offset: 0, count: pixelBytesPerView, channel: 1) == 0,
              countDominantPixels(pixels, offset: pixelBytesPerView, count: pixelBytesPerView, channel: 1) > 100,
              countDominantPixels(pixels, offset: pixelBytesPerView, count: pixelBytesPerView, channel: 2) == 0,
              image.redStatistics.submittedInstances == instanceCount / 2,
              image.greenStatistics.submittedInstances == instanceCount / 2,
              image.redStatistics.drawCalls == 1, image.greenStatistics.drawCalls == 1 else {
            throw SceneSnapshotReferenceError.image("tier \(instanceCount) did not render the expected red and green view/layer outputs")
        }

        for _ in 0..<warmupCount {
            _ = try submit(snapshot, renderer: renderer, colors: colors, depths: depths,
                           passes: passes, readback: readback, capturePixels: false,
                           width: width, height: height)
        }
        var commandEncode: [Double] = []
        var encode: [Double] = []
        var wall: [Double] = []
        var gpu: [Double] = []
        commandEncode.reserveCapacity(sampleCount)
        encode.reserveCapacity(sampleCount)
        wall.reserveCapacity(sampleCount)
        gpu.reserveCapacity(sampleCount)
        for _ in 0..<sampleCount {
            let sample = try submit(snapshot, renderer: renderer, colors: colors, depths: depths,
                                    passes: passes, readback: readback, capturePixels: false,
                                    width: width, height: height)
            commandEncode.append(sample.commandAndEncodeMilliseconds)
            encode.append(sample.encodeMilliseconds)
            wall.append(sample.wallMilliseconds)
            gpu.append(sample.gpuMilliseconds)
        }
        guard let commandStats = FrameStatistics(milliseconds: commandEncode),
              let encodeStats = FrameStatistics(milliseconds: encode),
              let wallStats = FrameStatistics(milliseconds: wall),
              let gpuStats = FrameStatistics(milliseconds: gpu) else {
            throw SceneSnapshotReferenceError.statistics
        }
        print("\(instanceCount) | \(image.redStatistics.submittedInstances)/\(image.greenStatistics.submittedInstances) | \(image.redStatistics.drawCalls)/\(image.greenStatistics.drawCalls) | \(format(commandStats.medianMilliseconds))/\(format(commandStats.p95Milliseconds)) | \(format(encodeStats.medianMilliseconds))/\(format(encodeStats.p95Milliseconds)) | \(format(gpuStats.medianMilliseconds))/\(format(gpuStats.p95Milliseconds))/\(format(gpuStats.p99Milliseconds)) | \(format(wallStats.medianMilliseconds))/\(format(wallStats.p95Milliseconds))")
    }
    print("Timing is synthetic and serial; no display cadence, authored scene, thermal run, 4K target, or production performance claim is implied.")
}

/// Measures generic scene submission through the renderer's standard instance budget.
/// The fixture and timings remain synthetic and do not represent presentation or authored content.
func runSceneSnapshotScaleReport() throws {
    let width = 1280
    let height = 720
    let warmupCount = 5
    let sampleCount = 30
    let instanceTiers = [1_024, 4_096, 16_384, SceneSnapshotRendererBudget.standard.maximumInstances]
    guard let device = MTLCreateSystemDefaultDevice() else { throw SceneSnapshotReferenceError.unavailable }

    let rendererBudget = SceneSnapshotRendererBudget(
        maximumMeshes: 2, maximumInstances: instanceTiers.last!,
        maximumResourceBytes: 32 * 1_024 * 1_024, maximumDrawCalls: 2
    )!
    let renderer = try SceneSnapshotRenderer(
        device: device, color: .bgra8Unorm_srgb,
        meshes: [SceneRenderMesh(identifier: identifier(2), mesh: makeQuad(color: [0.03, 0.9, 0.06])),
                 SceneRenderMesh(identifier: identifier(7), mesh: makeQuad(color: [0.95, 0.04, 0.03]))],
        budget: rendererBudget
    )
    let origin = WorldPosition(meters: .zero)!
    let projection = ScenePerspectiveProjection(verticalFieldOfViewRadians: Float.pi / 3,
                                                aspectRatio: Float(width) / Float(height),
                                                nearPlaneMeters: 0.1, farPlaneMeters: 100)!
    let redKey = SceneRenderDirectionalLight(directionTowardLight: [0, 0, 1],
                                            linearColor: [1, 0, 0], intensity: 3)!
    let greenKey = SceneRenderDirectionalLight(directionTowardLight: [0, 0, 1],
                                              linearColor: [0, 1, 0], intensity: 3)!
    let views = [makeView(1, cameraX: -0.05, origin: origin, projection: projection,
                          directionalLight: redKey),
                 makeView(2, cameraX: 0.05, origin: origin, projection: projection,
                          directionalLight: greenKey)]
    let colors = try makeTargetPair(device: device, format: .bgra8Unorm_srgb, width: width, height: height)
    let depths = try makeTargetPair(device: device, format: StreetRenderer.depthFormat, width: width, height: height)
    let passes = [makePass(color: colors[0], depth: depths[0]), makePass(color: colors[1], depth: depths[1])]
    let pixelBytesPerView = width * height * 4
    guard let readback = device.makeBuffer(length: pixelBytesPerView * 2, options: .storageModeShared) else {
        throw SceneSnapshotReferenceError.resource
    }
    let targetAllocatedBytes = colors.reduce(0) { $0 + $1.allocatedSize }
        + depths.reduce(0) { $0 + $1.allocatedSize }

    print("Generic scene snapshot scale report (offscreen, synthetic)")
    print("Device: \(device.name); OS: \(ProcessInfo.processInfo.operatingSystemVersionString)")
    print("Resolution: \(width)x\(height); views: 2; warmups: \(warmupCount); samples/tier: \(sampleCount)")
    print("Instance tiers: \(instanceTiers.map { $0.formatted() }.joined(separator: ", ")); standard renderer limit: \(SceneSnapshotRendererBudget.standard.maximumInstances.formatted())")
    print("Renderer logical bytes: \(renderer.logicalResourceByteCount); color/depth target allocated bytes: \(targetAllocatedBytes)")
    print("Instances | visible/view | draws/view | CPU encode p50/p95 ms | GPU p50/p95/p99 ms | serial wall p50/p95 ms")

    for (tierIndex, instanceCount) in instanceTiers.enumerated() {
        let snapshot = try makeSnapshot(frameIdentifier: UInt64(10_000 + tierIndex),
                                        instanceCount: instanceCount, views: views)
        let image = try submit(snapshot, renderer: renderer, colors: colors, depths: depths,
                              passes: passes, readback: readback, capturePixels: true,
                              width: width, height: height)
        guard let pixels = image.pixels,
              countDominantPixels(pixels, offset: 0, count: pixelBytesPerView, channel: 2) > 100,
              countDominantPixels(pixels, offset: 0, count: pixelBytesPerView, channel: 1) == 0,
              countDominantPixels(pixels, offset: pixelBytesPerView, count: pixelBytesPerView, channel: 1) > 100,
              countDominantPixels(pixels, offset: pixelBytesPerView, count: pixelBytesPerView, channel: 2) == 0,
              image.redStatistics.submittedInstances == instanceCount / 2,
              image.greenStatistics.submittedInstances == instanceCount / 2,
              image.redStatistics.drawCalls == 1, image.greenStatistics.drawCalls == 1 else {
            throw SceneSnapshotReferenceError.image("scale tier \(instanceCount) did not render the expected isolated view/layer outputs")
        }

        for _ in 0..<warmupCount {
            _ = try submit(snapshot, renderer: renderer, colors: colors, depths: depths,
                           passes: passes, readback: readback, capturePixels: false,
                           width: width, height: height)
        }
        var samples: [SceneSnapshotSample] = []
        samples.reserveCapacity(sampleCount)
        for _ in 0..<sampleCount {
            samples.append(try submit(snapshot, renderer: renderer, colors: colors, depths: depths,
                                      passes: passes, readback: readback, capturePixels: false,
                                      width: width, height: height))
        }
        guard let encode = FrameStatistics(milliseconds: samples.map(\.encodeMilliseconds)),
              let gpu = FrameStatistics(milliseconds: samples.map(\.gpuMilliseconds)),
              let wall = FrameStatistics(milliseconds: samples.map(\.wallMilliseconds)) else {
            throw SceneSnapshotReferenceError.statistics
        }
        print("\(instanceCount.formatted()) | \(image.redStatistics.submittedInstances.formatted())/\(image.greenStatistics.submittedInstances.formatted()) | 1/1 | \(format(encode.medianMilliseconds))/\(format(encode.p95Milliseconds)) | \(format(gpu.medianMilliseconds))/\(format(gpu.p95Milliseconds))/\(format(gpu.p99Milliseconds)) | \(format(wall.medianMilliseconds))/\(format(wall.p95Milliseconds))")
    }
    print("This probes CPU submission and GPU drawing at the standard renderer input limit. It does not measure display cadence, authored scenes, sustained thermals, 4K, or production performance.")
}

/// Matched direct-versus-render-graph output check using the same renderer, scene and passes.
func runSceneSnapshotGraphReference() throws {
    let width = 1280
    let height = 720
    let warmupCount = 10
    let sampleCount = 120
    let instanceTiers = [64, 256, 1024]
    guard let device = MTLCreateSystemDefaultDevice() else { throw SceneSnapshotReferenceError.unavailable }

    let renderer = try SceneSnapshotRenderer(
        device: device, color: .bgra8Unorm_srgb,
        meshes: [SceneRenderMesh(identifier: identifier(2), mesh: makeQuad(color: [0.03, 0.9, 0.06])),
                 SceneRenderMesh(identifier: identifier(7), mesh: makeQuad(color: [0.95, 0.04, 0.03]))],
        budget: SceneSnapshotRendererBudget(maximumMeshes: 2, maximumInstances: instanceTiers.last!,
                                            maximumResourceBytes: 2 * 1_024 * 1_024,
                                            maximumDrawCalls: 2)!
    )
    let origin = WorldPosition(meters: .zero)!
    let projection = ScenePerspectiveProjection(verticalFieldOfViewRadians: Float.pi / 3,
                                                aspectRatio: Float(width) / Float(height),
                                                nearPlaneMeters: 0.1, farPlaneMeters: 100)!
    let redKey = SceneRenderDirectionalLight(directionTowardLight: [0, 0, 1],
                                             linearColor: [1, 0, 0], intensity: 3)!
    let greenKey = SceneRenderDirectionalLight(directionTowardLight: [0, 0, 1],
                                               linearColor: [0, 1, 0], intensity: 3)!
    let views = [makeView(1, cameraX: -0.05, origin: origin, projection: projection,
                          directionalLight: redKey),
                 makeView(2, cameraX: 0.05, origin: origin, projection: projection,
                          directionalLight: greenKey)]

    let directColors = try makeTargetPair(device: device, format: .bgra8Unorm_srgb,
                                          width: width, height: height)
    let directDepths = try makeTargetPair(device: device, format: StreetRenderer.depthFormat,
                                          width: width, height: height)
    let directPasses = [makePass(color: directColors[0], depth: directDepths[0]),
                        makePass(color: directColors[1], depth: directDepths[1])]
    let perSetBudget = 32 * 1_024 * 1_024
    let aggregateTargetBudget = try SceneSnapshotRenderTargetResidencyBudget(
        maximumByteCount: 64 * 1_024 * 1_024
    )
    let graphTargets = try (0..<2).map { _ in
        try SceneSnapshotRenderTargetSet(device: device, colorPixelFormat: .bgra8Unorm_srgb,
                                         width: width, height: height,
                                         allocationBudgetBytes: perSetBudget,
                                         residencyBudget: aggregateTargetBudget)
    }
    let graphPasses = graphTargets.map { $0.makeRenderPassDescriptor() }
    let pixelBytesPerView = width * height * 4
    guard let readback = device.makeBuffer(length: pixelBytesPerView * 2, options: .storageModeShared) else {
        throw SceneSnapshotReferenceError.resource
    }
    let directAllocatedBytes = directColors.reduce(0) { $0 + $1.allocatedSize }
        + directDepths.reduce(0) { $0 + $1.allocatedSize }
    let graphAllocatedBytes = graphTargets.reduce(0) { $0 + $1.allocatedByteCount }
    let graphLogicalBytes = graphTargets.reduce(0) { $0 + $1.logicalByteCount }

    print("Generic scene targets: direct versus render graph (offscreen, synthetic)")
    print("Device: \(device.name); OS: \(ProcessInfo.processInfo.operatingSystemVersionString)")
    print("Resolution: \(width)x\(height); views: 2; warmups: \(warmupCount); samples per path/tier: \(sampleCount)")
    print("Per-view directional keys: red and green at relative intensity 3; shadows off")
    print("Direct color/depth allocated bytes: \(directAllocatedBytes); graph logical/allocated bytes: \(graphLogicalBytes)/\(graphAllocatedBytes); per graph target-set budget: \(perSetBudget); aggregate target reserved/peak: \(aggregateTargetBudget.reservedByteCount)/\(aggregateTargetBudget.peakReservedByteCount) of \(aggregateTargetBudget.maximumByteCount)")
    print("Each sample renders both selected views in one command buffer. Paths alternate order; image equality is exact byte comparison.")
    print("Instances | path | visible per view | draw calls per view | CPU encode p50/p95 ms | GPU p50/p95/p99 ms | serial wall p50/p95 ms")

    for (tierIndex, instanceCount) in instanceTiers.enumerated() {
        let snapshot = try makeSnapshot(frameIdentifier: UInt64(100 + tierIndex), instanceCount: instanceCount,
                                        views: views)
        let directImage = try submit(snapshot, renderer: renderer, colors: directColors, depths: directDepths,
                                     passes: directPasses, readback: readback, capturePixels: true,
                                     width: width, height: height)
        let graphImage = try submitGraph(snapshot, renderer: renderer, targets: graphTargets,
                                         passes: graphPasses, readback: readback, capturePixels: true,
                                         width: width, height: height)
        let expectedPerView = instanceCount / 2
        guard let directPixels = directImage.pixels, let graphPixels = graphImage.pixels,
              directPixels == graphPixels,
              countDominantPixels(directPixels, offset: 0, count: pixelBytesPerView, channel: 2) > 100,
              countDominantPixels(directPixels, offset: 0, count: pixelBytesPerView, channel: 1) == 0,
              countDominantPixels(directPixels, offset: pixelBytesPerView, count: pixelBytesPerView, channel: 1) > 100,
              countDominantPixels(directPixels, offset: pixelBytesPerView, count: pixelBytesPerView, channel: 2) == 0,
              directImage.redStatistics.submittedInstances == expectedPerView,
              directImage.greenStatistics.submittedInstances == expectedPerView,
              graphImage.redStatistics.submittedInstances == expectedPerView,
              graphImage.greenStatistics.submittedInstances == expectedPerView,
              directImage.redStatistics.drawCalls == 1, directImage.greenStatistics.drawCalls == 1,
              graphImage.redStatistics.drawCalls == 1, graphImage.greenStatistics.drawCalls == 1 else {
            throw SceneSnapshotReferenceError.image("direct and graph target outputs differed at tier \(instanceCount)")
        }

        for warmup in 0..<warmupCount {
            if warmup.isMultiple(of: 2) {
                _ = try submit(snapshot, renderer: renderer, colors: directColors, depths: directDepths,
                               passes: directPasses, readback: readback, capturePixels: false,
                               width: width, height: height)
                _ = try submitGraph(snapshot, renderer: renderer, targets: graphTargets,
                                    passes: graphPasses, readback: readback, capturePixels: false,
                                    width: width, height: height)
            } else {
                _ = try submitGraph(snapshot, renderer: renderer, targets: graphTargets,
                                    passes: graphPasses, readback: readback, capturePixels: false,
                                    width: width, height: height)
                _ = try submit(snapshot, renderer: renderer, colors: directColors, depths: directDepths,
                               passes: directPasses, readback: readback, capturePixels: false,
                               width: width, height: height)
            }
        }

        var directSamples: [SceneSnapshotSample] = []
        var graphSamples: [SceneSnapshotSample] = []
        directSamples.reserveCapacity(sampleCount)
        graphSamples.reserveCapacity(sampleCount)
        for sampleIndex in 0..<sampleCount {
            if sampleIndex.isMultiple(of: 2) {
                directSamples.append(try submit(snapshot, renderer: renderer,
                                                colors: directColors, depths: directDepths,
                                                passes: directPasses, readback: readback,
                                                capturePixels: false, width: width, height: height))
                graphSamples.append(try submitGraph(snapshot, renderer: renderer,
                                                    targets: graphTargets, passes: graphPasses,
                                                    readback: readback, capturePixels: false,
                                                    width: width, height: height))
            } else {
                graphSamples.append(try submitGraph(snapshot, renderer: renderer,
                                                    targets: graphTargets, passes: graphPasses,
                                                    readback: readback, capturePixels: false,
                                                    width: width, height: height))
                directSamples.append(try submit(snapshot, renderer: renderer,
                                                colors: directColors, depths: directDepths,
                                                passes: directPasses, readback: readback,
                                                capturePixels: false, width: width, height: height))
            }
        }
        try printComparisonSamples("direct", instanceCount: instanceCount, samples: directSamples)
        try printComparisonSamples("graph", instanceCount: instanceCount, samples: graphSamples)
    }
    print("This matched offscreen test does not measure resize hitches, display cadence, authored scenes, sustained thermals, or production performance.")
}

private func submit(_ snapshot: RenderSceneSnapshot, renderer: SceneSnapshotRenderer,
                    colors: [any MTLTexture], depths: [any MTLTexture], passes: [MTLRenderPassDescriptor],
                    readback: any MTLBuffer, capturePixels: Bool, width: Int, height: Int) throws -> SceneSnapshotSample {
    let start = ProcessInfo.processInfo.systemUptime
    guard let command = renderer.queue.makeCommandBuffer() else { throw SceneSnapshotReferenceError.resource }
    let encodeStart = ProcessInfo.processInfo.systemUptime
    let red = try renderer.encode(snapshot: snapshot, viewIdentifier: identifier(1), layerMask: 1,
                                  pass: passes[0], command: command)
    let green = try renderer.encode(snapshot: snapshot, viewIdentifier: identifier(2), layerMask: 2,
                                    pass: passes[1], command: command)
    let encoded = ProcessInfo.processInfo.systemUptime
    if capturePixels {
        guard let blit = command.makeBlitCommandEncoder() else { throw SceneSnapshotReferenceError.resource }
        let rowBytes = width * 4
        for index in 0..<2 {
            blit.copy(from: colors[index], sourceSlice: 0, sourceLevel: 0,
                      sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                      sourceSize: MTLSize(width: width, height: height, depth: 1),
                      to: readback, destinationOffset: index * rowBytes * height,
                      destinationBytesPerRow: rowBytes, destinationBytesPerImage: rowBytes * height)
        }
        blit.endEncoding()
    }
    command.commit()
    command.waitUntilCompleted()
    let finished = ProcessInfo.processInfo.systemUptime
    guard command.status == .completed,
          command.gpuStartTime.isFinite, command.gpuEndTime.isFinite,
          command.gpuStartTime > 0, command.gpuEndTime > command.gpuStartTime else {
        throw SceneSnapshotReferenceError.command(command.error?.localizedDescription ?? "command did not complete")
    }
    var pixels: [UInt8]?
    if capturePixels {
        let bytes = readback.contents().assumingMemoryBound(to: UInt8.self)
        pixels = Array(UnsafeBufferPointer(start: bytes, count: width * height * 8))
    }
    return SceneSnapshotSample(commandAndEncodeMilliseconds: (encoded - start) * 1000,
                               encodeMilliseconds: (encoded - encodeStart) * 1000,
                               wallMilliseconds: (finished - start) * 1000,
                               gpuMilliseconds: (command.gpuEndTime - command.gpuStartTime) * 1000,
                               redStatistics: red, greenStatistics: green, pixels: pixels)
}

private func submitGraph(_ snapshot: RenderSceneSnapshot, renderer: SceneSnapshotRenderer,
                         targets: [SceneSnapshotRenderTargetSet], passes: [MTLRenderPassDescriptor],
                         readback: any MTLBuffer, capturePixels: Bool,
                         width: Int, height: Int) throws -> SceneSnapshotSample {
    let start = ProcessInfo.processInfo.systemUptime
    guard let command = renderer.queue.makeCommandBuffer() else { throw SceneSnapshotReferenceError.resource }
    let encodeStart = ProcessInfo.processInfo.systemUptime
    let red = try renderer.encode(snapshot: snapshot, viewIdentifier: identifier(1), layerMask: 1,
                                  renderTargets: targets[0], pass: passes[0], command: command)
    let green = try renderer.encode(snapshot: snapshot, viewIdentifier: identifier(2), layerMask: 2,
                                    renderTargets: targets[1], pass: passes[1], command: command)
    let encoded = ProcessInfo.processInfo.systemUptime
    if capturePixels {
        guard let blit = command.makeBlitCommandEncoder() else { throw SceneSnapshotReferenceError.resource }
        let rowBytes = width * 4
        for index in 0..<2 {
            blit.copy(from: targets[index].colorTexture, sourceSlice: 0, sourceLevel: 0,
                      sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                      sourceSize: MTLSize(width: width, height: height, depth: 1),
                      to: readback, destinationOffset: index * rowBytes * height,
                      destinationBytesPerRow: rowBytes, destinationBytesPerImage: rowBytes * height)
        }
        blit.endEncoding()
    }
    command.commit()
    command.waitUntilCompleted()
    let finished = ProcessInfo.processInfo.systemUptime
    guard command.status == .completed,
          command.gpuStartTime.isFinite, command.gpuEndTime.isFinite,
          command.gpuStartTime > 0, command.gpuEndTime > command.gpuStartTime else {
        throw SceneSnapshotReferenceError.command(command.error?.localizedDescription ?? "command did not complete")
    }
    var pixels: [UInt8]?
    if capturePixels {
        let bytes = readback.contents().assumingMemoryBound(to: UInt8.self)
        pixels = Array(UnsafeBufferPointer(start: bytes, count: width * height * 8))
    }
    return SceneSnapshotSample(commandAndEncodeMilliseconds: (encoded - start) * 1000,
                               encodeMilliseconds: (encoded - encodeStart) * 1000,
                               wallMilliseconds: (finished - start) * 1000,
                               gpuMilliseconds: (command.gpuEndTime - command.gpuStartTime) * 1000,
                               redStatistics: red, greenStatistics: green, pixels: pixels)
}

private func printComparisonSamples(_ path: String, instanceCount: Int,
                                    samples: [SceneSnapshotSample]) throws {
    guard let encode = FrameStatistics(milliseconds: samples.map(\.encodeMilliseconds)),
          let gpu = FrameStatistics(milliseconds: samples.map(\.gpuMilliseconds)),
          let wall = FrameStatistics(milliseconds: samples.map(\.wallMilliseconds)) else {
        throw SceneSnapshotReferenceError.statistics
    }
    let visible = samples.first?.redStatistics.submittedInstances ?? 0
    let draws = samples.first?.redStatistics.drawCalls ?? 0
    let secondVisible = samples.first?.greenStatistics.submittedInstances ?? 0
    let secondDraws = samples.first?.greenStatistics.drawCalls ?? 0
    print("\(instanceCount) | \(path) | \(visible)/\(secondVisible) | \(draws)/\(secondDraws) | \(format(encode.medianMilliseconds))/\(format(encode.p95Milliseconds)) | \(format(gpu.medianMilliseconds))/\(format(gpu.p95Milliseconds))/\(format(gpu.p99Milliseconds)) | \(format(wall.medianMilliseconds))/\(format(wall.p95Milliseconds))")
}

private func makeSnapshot(frameIdentifier: UInt64, instanceCount: Int,
                          views: [SceneRenderView]) throws -> RenderSceneSnapshot {
    let gridSize = Int(Double(instanceCount).squareRoot())
    guard gridSize * gridSize == instanceCount, gridSize.isMultiple(of: 2) else {
        throw SceneSnapshotReferenceError.invalidFixture
    }
    var instances: [SceneRenderInstance] = []
    instances.reserveCapacity(instanceCount)
    for row in 0..<gridSize {
        for column in 0..<gridSize {
            let value = row * gridSize + column
            let x = -7.0 + 14.0 * Double(column) / Double(gridSize - 1)
            let y = -4.0 + 8.0 * Double(row) / Double(gridSize - 1)
            let position = WorldPosition(meters: [x, y, -8])!
            let pose = SceneRenderPose(position: position, orientation: .identity,
                                       scale: SIMD3<Float>(repeating: 0.09))!
            let id = UInt64(value + 1)
            let mesh = value.isMultiple(of: 2) ? identifier(7) : identifier(2)
            let mask: UInt64 = value.isMultiple(of: 2) ? 1 : 2
            instances.append(SceneRenderInstance(identifier: identifier(id),
                                                 entityIdentifier: identifier(id + 2_000),
                                                 meshIdentifier: mesh, previousPose: pose,
                                                 currentPose: pose, visibilityMask: mask))
        }
    }
    guard let snapshot = RenderSceneSnapshot(
        frameIdentifier: frameIdentifier, interpolationAlpha: 1,
        views: views, instances: instances,
        budget: SceneRenderSnapshotBudget(maximumViews: 2, maximumInstances: instanceCount,
                                          maximumLogicalBytes: SceneRenderSnapshotBudget.maximumLogicalElementBytes)!
    ) else { throw SceneSnapshotReferenceError.invalidFixture }
    return snapshot
}

private func makeView(_ rawID: UInt64, cameraX: Double, origin: WorldPosition,
                      projection: ScenePerspectiveProjection,
                      directionalLight: SceneRenderDirectionalLight? = nil) -> SceneRenderView {
    let position = WorldPosition(meters: [cameraX, 0, 0])!
    let pose = SceneCameraPose(position: position, orientation: .identity)
    return SceneRenderView(identifier: identifier(rawID), previousCameraPose: pose, currentCameraPose: pose,
                           projection: projection, worldOrigin: origin,
                           maximumAxisOffsetMeters: 10_000, visibilityMask: 3,
                           directionalLight: directionalLight)!
}

private func makeQuad(color: SIMD3<Float>) -> SceneMesh {
    let normal = SIMD3<Float>(0, 0, 1)
    let vertices = [
        SceneMesh.Vertex(position: [-1, -1, 0], normal: normal),
        SceneMesh.Vertex(position: [1, -1, 0], normal: normal),
        SceneMesh.Vertex(position: [1, 1, 0], normal: normal),
        SceneMesh.Vertex(position: [-1, 1, 0], normal: normal)
    ]
    let factors = SceneMesh.MetallicRoughness(metallic: 0, roughness: 0.8)!
    return SceneMesh(vertices: vertices, indices: [0, 1, 2, 0, 2, 3],
                     linearColor: color, metallicRoughness: factors)!
}

private func makeTargetPair(device: any MTLDevice, format: MTLPixelFormat,
                            width: Int, height: Int) throws -> [any MTLTexture] {
    var textures: [any MTLTexture] = []
    for _ in 0..<2 {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format,
                                                                   width: width, height: height,
                                                                   mipmapped: false)
        descriptor.storageMode = .private
        descriptor.usage = .renderTarget
        guard let texture = device.makeTexture(descriptor: descriptor) else {
            throw SceneSnapshotReferenceError.resource
        }
        textures.append(texture)
    }
    return textures
}

private func makePass(color: any MTLTexture, depth: any MTLTexture) -> MTLRenderPassDescriptor {
    let pass = MTLRenderPassDescriptor()
    pass.colorAttachments[0].texture = color
    pass.colorAttachments[0].loadAction = .clear
    pass.colorAttachments[0].storeAction = .store
    pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)
    pass.depthAttachment.texture = depth
    pass.depthAttachment.loadAction = .clear
    pass.depthAttachment.storeAction = .dontCare
    pass.depthAttachment.clearDepth = 1
    return pass
}

private func countDominantPixels(_ bytes: [UInt8], offset: Int, count: Int, channel: Int) -> Int {
    var matches = 0
    for pixel in stride(from: offset, to: offset + count, by: 4) {
        let dominant = Int(bytes[pixel + channel])
        let otherA = Int(bytes[pixel])
        let otherB = Int(bytes[pixel + (channel == 2 ? 1 : 2)])
        if dominant > 40, dominant > otherA + 20, dominant > otherB + 20 { matches += 1 }
    }
    return matches
}

private func identifier(_ rawValue: UInt64) -> SceneRenderIdentifier { SceneRenderIdentifier(rawValue: rawValue)! }
private func format(_ value: Double) -> String { String(format: "%.4f", value) }
