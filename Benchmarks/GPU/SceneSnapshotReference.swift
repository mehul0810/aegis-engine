import AegisCore
import AegisMetal
import CryptoKit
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
    let frameIdentifier: UInt64
    let completed: Bool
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

/// Compares full-detail and opt-in LOD submission for the same bounded synthetic scene.
/// The planar meshes differ in tessellation only, so their offscreen images must match exactly.
func runSceneSnapshotLODReport(engineRevision: String? = nil) throws {
    let width = 1280
    let height = 720
    let warmupCount = 5
    let sampleCount = 30
    let repeatedEvidenceFrameCount = 4
    let instanceTiers = [256, 1_024, 4_096]
    let subdivisions = 16
    let projectedErrorBudget: Float = 0.5
    let geometricErrorMeters: Float = 0.000_001
    guard let device = MTLCreateSystemDefaultDevice() else { throw SceneSnapshotReferenceError.unavailable }
    guard let redFull = makeTessellatedQuad(color: [0.95, 0.04, 0.03], subdivisions: subdivisions),
          let greenFull = makeTessellatedQuad(color: [0.03, 0.9, 0.06], subdivisions: subdivisions) else {
        throw SceneSnapshotReferenceError.invalidFixture
    }

    let redID = identifier(7)
    let greenID = identifier(2)
    let redCoarseID = identifier(8)
    let greenCoarseID = identifier(3)
    let redCoarse = makeQuad(color: [0.95, 0.04, 0.03])
    let greenCoarse = makeQuad(color: [0.03, 0.9, 0.06])
    guard let fullError = SceneRenderLODLevel(meshIdentifier: redID, geometricErrorMeters: 0),
          let redCoarseError = SceneRenderLODLevel(meshIdentifier: redCoarseID,
                                                   geometricErrorMeters: geometricErrorMeters),
          let greenFullError = SceneRenderLODLevel(meshIdentifier: greenID, geometricErrorMeters: 0),
          let greenCoarseError = SceneRenderLODLevel(meshIdentifier: greenCoarseID,
                                                     geometricErrorMeters: geometricErrorMeters),
          let redLOD = SceneRenderLODGroup(identifier: redID, levels: [fullError, redCoarseError]),
          let greenLOD = SceneRenderLODGroup(identifier: greenID, levels: [greenFullError, greenCoarseError]) else {
        throw SceneSnapshotReferenceError.invalidFixture
    }

    let rendererBudget = SceneSnapshotRendererBudget(maximumMeshes: 4,
                                                     maximumInstances: instanceTiers.last!,
                                                     maximumResourceBytes: 4 * 1_024 * 1_024,
                                                     maximumDrawCalls: 2)!
    let renderer = try SceneSnapshotRenderer(
        device: device, color: .bgra8Unorm_srgb,
        meshes: [SceneRenderMesh(identifier: greenID, mesh: greenFull),
                 SceneRenderMesh(identifier: redID, mesh: redFull),
                 SceneRenderMesh(identifier: greenCoarseID, mesh: greenCoarse),
                 SceneRenderMesh(identifier: redCoarseID, mesh: redCoarse)],
        budget: rendererBudget, lodGroups: [redLOD, greenLOD]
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
    let fullTriangleCount = redFull.indices.count / 3
    let coarseTriangleCount = redCoarse.indices.count / 3
    guard greenFull.indices.count / 3 == fullTriangleCount,
          greenCoarse.indices.count / 3 == coarseTriangleCount,
          coarseTriangleCount < fullTriangleCount else {
        throw SceneSnapshotReferenceError.invalidFixture
    }

    print("Generic scene snapshot LOD comparison (offscreen, synthetic)")
    let operatingSystem = ProcessInfo.processInfo.operatingSystemVersionString
    print("Device: \(device.name); OS: \(operatingSystem)")
    if let engineRevision {
        guard engineRevision.count == 40,
              engineRevision.allSatisfy({ $0.isHexDigit }) else {
            throw SceneSnapshotReferenceError.invalidFixture
        }
        print("Engine revision: \(engineRevision)")
    }
    print("Resolution: \(width)x\(height); views: 2; warmup pairs: \(warmupCount); measured pairs/tier: \(sampleCount)")
    print("Instance tiers: \(instanceTiers.map { $0.formatted() }.joined(separator: ", ")); full/coarse triangles per mesh: \(fullTriangleCount)/\(coarseTriangleCount)")
    print("Projected error budget: \(projectedErrorBudget) pixels; LOD geometric-error bound: \(geometricErrorMeters) meters")
    print("Renderer logical bytes: \(renderer.logicalResourceByteCount); color/depth target allocated bytes: \(targetAllocatedBytes)")
    print("Instances | path | visible/view | draws/view | submitted triangles/view | CPU encode p50/p95 ms | GPU p50/p95/p99 ms | serial wall p50/p95 ms")

    for (tierIndex, instanceCount) in instanceTiers.enumerated() {
        let snapshot = try makeSnapshot(frameIdentifier: UInt64(20_000 + tierIndex),
                                        instanceCount: instanceCount, views: views)
        let visiblePerView = instanceCount / 2
        let expectedFullTriangles = fullTriangleCount * visiblePerView
        let expectedCoarseTriangles = coarseTriangleCount * visiblePerView
        let fullImage = try submit(snapshot, renderer: renderer, colors: colors, depths: depths,
                                   passes: passes, readback: readback, capturePixels: true,
                                   width: width, height: height)
        let lodImage = try submit(snapshot, renderer: renderer, colors: colors, depths: depths,
                                  passes: passes, readback: readback, capturePixels: true,
                                  width: width, height: height,
                                  maximumProjectedErrorPixels: projectedErrorBudget)
        guard let fullPixels = fullImage.pixels, let lodPixels = lodImage.pixels,
              fullPixels == lodPixels,
              validLODImage(fullImage, instanceCount: instanceCount,
                            expectedTriangles: expectedFullTriangles,
                            pixelBytesPerView: pixelBytesPerView),
              validLODImage(lodImage, instanceCount: instanceCount,
                            expectedTriangles: expectedCoarseTriangles,
                            pixelBytesPerView: pixelBytesPerView) else {
            throw SceneSnapshotReferenceError.image("LOD tier \(instanceCount) changed pixels, layers, or submission counts")
        }

        var evidencePacket: [String: Any]?
        if let engineRevision {
            let expectedFullTriangles = fullTriangleCount * visiblePerView
            let expectedCoarseTriangles = coarseTriangleCount * visiblePerView
            var residency = try prepareSyntheticLODResidency(
                engineRevision: engineRevision, deviceName: device.name,
                fullTriangles: fullImage.redStatistics.submittedTriangles,
                coarseTriangles: lodImage.redStatistics.submittedTriangles
            )
            let selection = residency.selection
            guard let selectedID = selection.selectedID else {
                throw SceneSnapshotReferenceError.image("TechniqueCatalog did not select a qualified LOD path")
            }
            let appliedID = selectedID
            let selectedErrorBudget = appliedID == "scene.snapshot.lod.screen-space"
                ? projectedErrorBudget : nil
            let selectedImage = try submit(snapshot, renderer: renderer, colors: colors, depths: depths,
                                           passes: passes, readback: readback, capturePixels: true,
                                           width: width, height: height,
                                           maximumProjectedErrorPixels: selectedErrorBudget)
            let rendererObservedID = observedLODTechnique(
                selectedImage, fullTriangles: expectedFullTriangles,
                coarseTriangles: expectedCoarseTriangles
            )
            guard let rendererObservedID,
                  selectedImage.pixels == lodPixels,
                  validLODImage(selectedImage, instanceCount: instanceCount,
                                expectedTriangles: expectedCoarseTriangles,
                                pixelBytesPerView: pixelBytesPerView) else {
                throw SceneSnapshotReferenceError.image("selected LOD technique did not drive the expected renderer submissions and readback")
            }
            guard let selectedPixels = selectedImage.pixels else {
                throw SceneSnapshotReferenceError.image("selected LOD readback was unavailable")
            }
            try validateTechniqueExecution(selectedID: selectedID, rendererObservedID: rendererObservedID)
            let residentBytesDuringSelectedRender = residency.budget.snapshot.currentEstimatedByteCount
            guard residentBytesDuringSelectedRender == residency.estimate.estimatedByteCount else {
                throw SceneSnapshotReferenceError.image("selected renderer ran without its residency charge")
            }

            guard let fallbackID = residency.fallbackSelection.selectedID else {
                throw SceneSnapshotReferenceError.image("over-budget LOD fallback selection was empty")
            }
            let fallbackImage = try submit(snapshot, renderer: renderer, colors: colors, depths: depths,
                                           passes: passes, readback: readback, capturePixels: true,
                                           width: width, height: height)
            guard let fallbackObservedID = observedLODTechnique(
                    fallbackImage, fullTriangles: expectedFullTriangles,
                    coarseTriangles: expectedCoarseTriangles
                  ), fallbackObservedID == fallbackID,
                  fallbackImage.pixels == fullPixels,
                  validLODImage(fallbackImage, instanceCount: instanceCount,
                                expectedTriangles: expectedFullTriangles,
                                pixelBytesPerView: pixelBytesPerView) else {
                throw SceneSnapshotReferenceError.image("over-budget fallback was not executed as full detail with matching readback")
            }
            try validateTechniqueExecution(selectedID: fallbackID, rendererObservedID: fallbackObservedID)
            let residentBytesDuringFallbackRender = residency.budget.snapshot.currentEstimatedByteCount
            let unobservedFallbackRejected = verifyUnobservedTechniqueExecutionRejection(selectedID: fallbackID)
            guard unobservedFallbackRejected,
                  residency.budget.release(residency.lease),
                  residency.budget.snapshot.currentEstimatedByteCount == 0 else {
                throw SceneSnapshotReferenceError.image("fallback execution control or LOD lease release failed")
            }

            let recoveredLease = try residency.budget.admit(residency.estimate, to: .resident)
            let recoveredSelection = try selectSyntheticLODTechnique(
                engineRevision: engineRevision, deviceName: device.name,
                fullTriangles: fullImage.redStatistics.submittedTriangles,
                coarseTriangles: lodImage.redStatistics.submittedTriangles,
                hasLODBudgetLease: true
            )
            guard let recoveredID = recoveredSelection.selectedID, recoveredID == selectedID else {
                throw SceneSnapshotReferenceError.image("LOD selector did not recover after residency release")
            }
            let recoveredImage = try submit(snapshot, renderer: renderer, colors: colors, depths: depths,
                                            passes: passes, readback: readback, capturePixels: true,
                                            width: width, height: height,
                                            maximumProjectedErrorPixels: projectedErrorBudget)
            guard let recoveredObservedID = observedLODTechnique(
                    recoveredImage, fullTriangles: expectedFullTriangles,
                    coarseTriangles: expectedCoarseTriangles
                  ), recoveredObservedID == recoveredID,
                  recoveredImage.pixels == lodPixels,
                  validLODImage(recoveredImage, instanceCount: instanceCount,
                                expectedTriangles: expectedCoarseTriangles,
                                pixelBytesPerView: pixelBytesPerView) else {
                throw SceneSnapshotReferenceError.image("recovered LOD was not executed with matching submission counts and readback")
            }
            try validateTechniqueExecution(selectedID: recoveredID, rendererObservedID: recoveredObservedID)
            let residentBytesDuringRecoveryRender = residency.budget.snapshot.currentEstimatedByteCount
            guard residentBytesDuringRecoveryRender == residency.estimate.estimatedByteCount else {
                throw SceneSnapshotReferenceError.image("recovered renderer ran without its residency charge")
            }
            guard residency.budget.release(recoveredLease),
                  residency.budget.snapshot.currentEstimatedByteCount == 0 else {
                throw SceneSnapshotReferenceError.image("recovered LOD residency lease was not released")
            }

            // Reuse the existing 1280x720 two-view scene, target pair, and readback buffer
            // for a small revision-bound frame trace. submit() waits for completion before
            // the shared readback is inspected, so every trace row corresponds to one frame.
            var repeatedFrameTrace: [[String: Any]] = []
            repeatedFrameTrace.reserveCapacity(repeatedEvidenceFrameCount)
            for frameIndex in 0..<repeatedEvidenceFrameCount {
                let frameIdentifier = UInt64(40_000 + tierIndex * repeatedEvidenceFrameCount + frameIndex)
                let evidenceSnapshot = try makeSnapshot(frameIdentifier: frameIdentifier,
                                                        instanceCount: instanceCount, views: views)
                let frame = try submit(evidenceSnapshot, renderer: renderer, colors: colors, depths: depths,
                                       passes: passes, readback: readback, capturePixels: true,
                                       width: width, height: height,
                                       maximumProjectedErrorPixels: projectedErrorBudget)
                guard let framePixels = frame.pixels,
                      frame.frameIdentifier == frameIdentifier, frame.completed,
                      observedLODTechnique(frame, fullTriangles: expectedFullTriangles,
                                           coarseTriangles: expectedCoarseTriangles) == selectedID,
                      framePixels == selectedPixels,
                      validLODImage(frame, instanceCount: instanceCount,
                                    expectedTriangles: expectedCoarseTriangles,
                                    pixelBytesPerView: pixelBytesPerView) else {
                    throw SceneSnapshotReferenceError.image("repeated frame \(frameIdentifier) did not complete with selected LOD submissions and matching readback")
                }
                repeatedFrameTrace.append([
                    "frameIdentifier": frame.frameIdentifier,
                    "completionStatus": "completed",
                    "selectedTechniqueID": selectedID,
                    "rendererObservedTechniqueID": observedLODTechnique(
                        frame, fullTriangles: expectedFullTriangles,
                        coarseTriangles: expectedCoarseTriangles
                    )!,
                    "submittedTrianglesPerView": frame.redStatistics.submittedTriangles,
                    "readbackSHA256": sceneSnapshotSHA256(Data(framePixels)),
                    "matchesSelectedReadback": framePixels == selectedPixels
                ])
            }
            let residencyPacket: [String: Any] = [
                "accountingKind": "caller_estimated_synthetic_index_bytes",
                "residentEstimateBytes": residency.estimate.estimatedByteCount,
                "residentBytesDuringSelectedRender": residentBytesDuringSelectedRender,
                "residentBytesDuringFallbackRender": residentBytesDuringFallbackRender,
                "overBudgetAdmissionRejected": true,
                "overBudgetFallbackTechniqueID": fallbackID,
                "fallbackRendererObservedTechniqueID": fallbackObservedID,
                "fallbackSubmittedTrianglesPerView": fallbackImage.redStatistics.submittedTriangles,
                "fallbackMatchesFullDetailReadback": fallbackImage.pixels == fullPixels,
                "recoveredTechniqueID": recoveredID,
                "recoveredRendererObservedTechniqueID": recoveredObservedID,
                "recoveredSubmittedTrianglesPerView": recoveredImage.redStatistics.submittedTriangles,
                "recoveredMatchesLODReadback": recoveredImage.pixels == lodPixels,
                "residentBytesDuringRecoveryRender": residentBytesDuringRecoveryRender,
                "peakEstimatedBytes": residency.budget.snapshot.peakEstimatedByteCount,
                "admissionRecoveredAfterRelease": true,
                "currentEstimatedBytesAfterRelease": residency.budget.snapshot.currentEstimatedByteCount
            ]

            let unqualifiedRejected = try verifyUnqualifiedLODRejection(
                engineRevision: engineRevision, deviceName: device.name,
                fullTriangles: fullImage.redStatistics.submittedTriangles,
                coarseTriangles: lodImage.redStatistics.submittedTriangles
            )
            let mismatchedExecutionRejected = verifyMismatchedLODExecutionRejection(
                selectedID: selectedID, fallbackID: "scene.snapshot.full-detail"
            )
            guard unqualifiedRejected, mismatchedExecutionRejected else {
                throw SceneSnapshotReferenceError.image("LOD positive or negative technique control failed")
            }

            let fixture = try sceneSnapshotLODFixtureDigest(
                width: width, height: height, instanceCount: instanceCount,
                subdivisions: subdivisions, fullTriangles: fullTriangleCount,
                coarseTriangles: coarseTriangleCount,
                projectedErrorBudget: projectedErrorBudget,
                geometricErrorMeters: geometricErrorMeters,
                repeatedEvidenceFrameCount: repeatedEvidenceFrameCount
            )
            evidencePacket = [
                "schemaVersion": 1,
                "engineRevision": engineRevision,
                "workloadID": "scene.snapshot.lod.synthetic.v1",
                "fixtureID": "scene-snapshot-lod-synthetic-v1",
                "fixtureSHA256": fixture,
                "hardwareScopeID": device.name,
                "resolution": ["width": width, "height": height],
                "instanceCount": instanceCount,
                "selectedTechniqueID": selectedID,
                "appliedTechniqueID": appliedID,
                "rendererObservedTechniqueID": rendererObservedID,
                "selectionReason": selection.reason.rawValue,
                "qualification": "qualified",
                "qualificationScope": "synthetic_workload_only",
                "qualificationEvidence": [
                    "cost": expectedCoarseTriangles,
                    "benefit": expectedFullTriangles - expectedCoarseTriangles,
                    "unit": "submitted_triangles_per_view"
                ],
                "residencyEvidence": residencyPacket,
                "rendererEvidence": [
                    "readbackSHA256": sceneSnapshotSHA256(Data(selectedPixels)),
                    "matchesFullDetailReadback": selectedPixels == fullPixels,
                    "redVisiblePixels": countDominantPixels(selectedPixels, offset: 0,
                                                               count: pixelBytesPerView, channel: 2),
                    "greenVisiblePixels": countDominantPixels(selectedPixels, offset: pixelBytesPerView,
                                                                 count: pixelBytesPerView, channel: 1),
                    "fullDetailSubmittedTrianglesPerView": fullImage.redStatistics.submittedTriangles,
                    "selectedSubmittedTrianglesPerView": selectedImage.redStatistics.submittedTriangles,
                    "drawCallsPerView": selectedImage.redStatistics.drawCalls
                ],
                "repeatedFrameEvidence": [
                    "sampleCount": repeatedEvidenceFrameCount,
                    "submissionMode": "serial_wait_and_readback",
                    "targetResourceEvidence": [
                        "targetKind": "two_color_two_depth_metal_textures",
                        "accountingKind": "metal_texture_allocated_size",
                        "allocatedBytes": targetAllocatedBytes,
                        "sameTargetPoolReusedAcrossFrames": true
                    ],
                    "frames": repeatedFrameTrace
                ],
                "negativeControls": [
                    "unqualifiedTechniqueFellBack": unqualifiedRejected,
                    "selectedRendererMismatchRejected": mismatchedExecutionRejected,
                    "fallbackWithoutRendererExecutionRejected": unobservedFallbackRejected,
                    "fallbackRendererExecutionConfirmed": fallbackObservedID == fallbackID,
                    "recoveredRendererExecutionConfirmed": recoveredObservedID == recoveredID
                ],
                "result": "passed"
            ]
        }

        var measuredPairs: [(full: SceneSnapshotSample, lod: SceneSnapshotSample, fullFirst: Bool)] = []
        measuredPairs.reserveCapacity(sampleCount)
        for pair in 0..<(warmupCount + sampleCount) {
            let measure = pair >= warmupCount
            let fullFirst = pair.isMultiple(of: 2)
            let fullSample: SceneSnapshotSample
            let lodSample: SceneSnapshotSample
            if fullFirst {
                fullSample = try submit(snapshot, renderer: renderer, colors: colors, depths: depths,
                                        passes: passes, readback: readback, capturePixels: false,
                                        width: width, height: height)
                lodSample = try submit(snapshot, renderer: renderer, colors: colors, depths: depths,
                                       passes: passes, readback: readback, capturePixels: false,
                                       width: width, height: height,
                                       maximumProjectedErrorPixels: projectedErrorBudget)
            } else {
                lodSample = try submit(snapshot, renderer: renderer, colors: colors, depths: depths,
                                       passes: passes, readback: readback, capturePixels: false,
                                       width: width, height: height,
                                       maximumProjectedErrorPixels: projectedErrorBudget)
                fullSample = try submit(snapshot, renderer: renderer, colors: colors, depths: depths,
                                        passes: passes, readback: readback, capturePixels: false,
                                        width: width, height: height)
            }
            guard validLODStatistics(fullSample, instanceCount: instanceCount,
                                     expectedTriangles: expectedFullTriangles),
                  validLODStatistics(lodSample, instanceCount: instanceCount,
                                     expectedTriangles: expectedCoarseTriangles) else {
                throw SceneSnapshotReferenceError.image("LOD tier \(instanceCount) submission counts changed during measurement")
            }
            if measure {
                measuredPairs.append((full: fullSample, lod: lodSample, fullFirst: fullFirst))
            }
        }

        try printLODComparisonSamples("full", instanceCount: instanceCount, samples: measuredPairs.map { $0.full })
        try printLODComparisonSamples("lod", instanceCount: instanceCount, samples: measuredPairs.map { $0.lod })
        if var packet = evidencePacket {
            let timingPairs: [[String: Any]] = measuredPairs.enumerated().map { index, pair in
                ["pairIndex": index,
                 "firstPath": pair.fullFirst ? "fullDetail" : "lod",
                 "fullDetail": lodTimingSample(pair.full),
                 "lod": lodTimingSample(pair.lod)]
            }
            #if DEBUG
            let buildConfiguration = "debug"
            #else
            let buildConfiguration = "release"
            #endif
            var timingEvidence: [String: Any] = [
                "protocolID": "scene-snapshot-lod-serial-timing-v1",
                "buildConfiguration": buildConfiguration,
                "operatingSystem": operatingSystem,
                "warmupPairCount": warmupCount,
                "pairs": timingPairs
            ]
            if let runnerClass = ProcessInfo.processInfo.environment["AEGIS_BENCHMARK_RUNNER_CLASS"] {
                timingEvidence["runnerClass"] = runnerClass
            }
            packet["timingEvidence"] = timingEvidence
            let packetData = try JSONSerialization.data(withJSONObject: packet, options: [.sortedKeys])
            print("Technique evidence: \(String(decoding: packetData, as: UTF8.self))")
        }
    }
    print("Matched synthetic geometry and serial timing only; this does not establish authored-scene image quality, target-device speedup, display cadence, sustained thermals, or production performance.")
}

private func lodTimingSample(_ sample: SceneSnapshotSample) -> [String: Double] {
    ["cpuEncodeMs": sample.encodeMilliseconds,
     "gpuMs": sample.gpuMilliseconds,
     "serialWallMs": sample.wallMilliseconds]
}

private func selectSyntheticLODTechnique(engineRevision: String, deviceName: String,
                                         fullTriangles: Int, coarseTriangles: Int,
                                         hasLODBudgetLease: Bool) throws
    -> TechniqueCatalog.Decision {
    guard fullTriangles > coarseTriangles, coarseTriangles >= 0,
          let fullEvidence = TechniqueCatalog.Measurement(
            engineRevision: engineRevision, workloadID: "scene.snapshot.lod.synthetic.v1",
            hardwareScopeID: deviceName, cost: Double(fullTriangles), benefit: 0
          ),
          let lodEvidence = TechniqueCatalog.Measurement(
            engineRevision: engineRevision, workloadID: "scene.snapshot.lod.synthetic.v1",
            hardwareScopeID: deviceName, cost: Double(coarseTriangles),
            benefit: Double(fullTriangles - coarseTriangles)
          ) else {
        throw SceneSnapshotReferenceError.invalidFixture
    }
    let fullID = "scene.snapshot.full-detail"
    let lodID = "scene.snapshot.lod.screen-space"
    let catalog = try TechniqueCatalog([
        .init(id: fullID, qualification: .qualified, qualificationEvidence: fullEvidence),
        .init(id: lodID, qualification: .qualified,
              requiredDeviceFeatures: ["metal.offscreen-rendering"],
              requiredResources: ["offscreen-targets", "shared-readback", "lod-residency-lease"],
              qualificationEvidence: lodEvidence, fallbackID: fullID)
    ])
    let environment = TechniqueCatalog.Environment(
        engineRevision: engineRevision, workloadID: "scene.snapshot.lod.synthetic.v1",
        hardwareScopeID: deviceName, apiAvailability: [:], deviceAvailability: .available,
        deviceSupport: ["metal.offscreen-rendering": .supported],
        commandQueueAvailability: .available,
        resourceAvailability: ["offscreen-targets": .available, "shared-readback": .available,
                              "lod-residency-lease": hasLODBudgetLease ? .available : .unavailable]
    )
    return catalog.select(preferences: [lodID, fullID], environment: environment)
}

private struct SyntheticLODResidencyEvidence {
    let selection: TechniqueCatalog.Decision
    let budget: ResourceResidencyBudget
    let lease: ResourceResidencyLease
    let estimate: ResourceResidencyEstimate
    let engineRevision: String
    let deviceName: String
    let fullTriangles: Int
    let coarseTriangles: Int
    let fallbackSelection: TechniqueCatalog.Decision
}

/// Drives the LOD selector from a real ResourceResidencyBudget lease. The byte values are
/// deterministic caller estimates for this synthetic index workload, not Metal or OS readings.
private func prepareSyntheticLODResidency(engineRevision: String, deviceName: String,
                                          fullTriangles: Int, coarseTriangles: Int) throws
    -> SyntheticLODResidencyEvidence {
    guard fullTriangles > coarseTriangles, coarseTriangles > 0,
          let estimate = ResourceResidencyEstimate(
            logicalByteCount: coarseTriangles * MemoryLayout<UInt32>.size,
            estimatedByteCount: coarseTriangles * MemoryLayout<UInt32>.size
          ) else { throw SceneSnapshotReferenceError.invalidFixture }
    let bytes = estimate.estimatedByteCount
    guard let limits = ResourceResidencyBudgetLimits(
        maximumDecodePeakEstimatedBytes: .max, maximumStagingEstimatedBytes: .max,
        maximumResidentEstimatedBytes: .max, maximumInFlightRetirementEstimatedBytes: .max,
        maximumTotalEstimatedBytes: bytes, maximumTotalLogicalBytes: bytes, maximumLiveLeaseCount: 4
    ) else { throw SceneSnapshotReferenceError.invalidFixture }
    let budget = ResourceResidencyBudget(limits: limits)
    let firstLease = try budget.admit(estimate, to: .resident)
    let selected = try selectSyntheticLODTechnique(
        engineRevision: engineRevision, deviceName: deviceName,
        fullTriangles: fullTriangles, coarseTriangles: coarseTriangles, hasLODBudgetLease: true
    )
    guard selected.selectedID == "scene.snapshot.lod.screen-space",
          budget.snapshot.resident.estimatedByteCount == bytes else {
        throw SceneSnapshotReferenceError.image("resident LOD selector positive control failed")
    }

    var overBudgetRejected = false
    do {
        _ = try budget.admit(estimate, to: .resident)
    } catch ResourceResidencyBudgetError.totalEstimatedBudgetExceeded(_, _) {
        overBudgetRejected = true
    }
    let fallback = try selectSyntheticLODTechnique(
        engineRevision: engineRevision, deviceName: deviceName,
        fullTriangles: fullTriangles, coarseTriangles: coarseTriangles, hasLODBudgetLease: false
    )
    guard overBudgetRejected, fallback.selectedID == "scene.snapshot.full-detail" else {
        throw SceneSnapshotReferenceError.image("LOD budget rejection or fallback control failed")
    }

    guard fallback.selectedID == "scene.snapshot.full-detail" else {
        throw SceneSnapshotReferenceError.image("LOD budget fallback selection was empty")
    }
    return SyntheticLODResidencyEvidence(selection: selected, budget: budget, lease: firstLease,
                                         estimate: estimate, engineRevision: engineRevision,
                                         deviceName: deviceName, fullTriangles: fullTriangles,
                                         coarseTriangles: coarseTriangles, fallbackSelection: fallback)
}

private func observedLODTechnique(_ sample: SceneSnapshotSample, fullTriangles: Int,
                                 coarseTriangles: Int) -> String? {
    let triangles = sample.redStatistics.submittedTriangles
    guard sample.greenStatistics.submittedTriangles == triangles else { return nil }
    if triangles == coarseTriangles { return "scene.snapshot.lod.screen-space" }
    if triangles == fullTriangles { return "scene.snapshot.full-detail" }
    return nil
}

private func validateTechniqueExecution(selectedID: String, rendererObservedID: String?) throws {
    guard let rendererObservedID else {
        throw SceneSnapshotReferenceError.image("selected technique \(selectedID) has no renderer execution evidence")
    }
    guard selectedID == rendererObservedID else {
        throw SceneSnapshotReferenceError.image(
            "selected technique \(selectedID) differs from renderer-observed technique \(rendererObservedID)"
        )
    }
}

private func verifyUnobservedTechniqueExecutionRejection(selectedID: String) -> Bool {
    do {
        try validateTechniqueExecution(selectedID: selectedID, rendererObservedID: nil)
        return false
    } catch {
        return true
    }
}

private func verifyUnqualifiedLODRejection(engineRevision: String, deviceName: String,
                                           fullTriangles: Int, coarseTriangles: Int) throws -> Bool {
    guard fullTriangles > coarseTriangles, coarseTriangles >= 0,
          let fullEvidence = TechniqueCatalog.Measurement(
        engineRevision: engineRevision, workloadID: "scene.snapshot.lod.synthetic.v1",
        hardwareScopeID: deviceName, cost: Double(fullTriangles), benefit: 0
    ) else { throw SceneSnapshotReferenceError.invalidFixture }
    let fullID = "scene.snapshot.full-detail"
    let lodID = "scene.snapshot.lod.screen-space"
    let catalog = try TechniqueCatalog([
        .init(id: fullID, qualification: .qualified, qualificationEvidence: fullEvidence),
        .init(id: lodID, qualification: .experimental, fallbackID: fullID)
    ])
    let environment = TechniqueCatalog.Environment(
        engineRevision: engineRevision, workloadID: "scene.snapshot.lod.synthetic.v1",
        hardwareScopeID: deviceName, apiAvailability: [:], deviceAvailability: .available,
        deviceSupport: ["metal.offscreen-rendering": .supported],
        commandQueueAvailability: .available,
        resourceAvailability: ["offscreen-targets": .available, "shared-readback": .available]
    )
    let decision = catalog.select(preferences: [lodID], environment: environment)
    guard let selectedID = decision.selectedID, selectedID == fullID,
          decision.rejections.contains(.experimentalOptInRequired(lodID)) else { return false }
    try validateTechniqueExecution(selectedID: selectedID, rendererObservedID: fullID)
    return true
}

private func verifyMismatchedLODExecutionRejection(selectedID: String, fallbackID: String) -> Bool {
    do {
        try validateTechniqueExecution(selectedID: selectedID, rendererObservedID: fallbackID)
        return false
    } catch {
        return true
    }
}

private func sceneSnapshotLODFixtureDigest(width: Int, height: Int, instanceCount: Int,
                                           subdivisions: Int, fullTriangles: Int,
                                           coarseTriangles: Int, projectedErrorBudget: Float,
                                           geometricErrorMeters: Float,
                                           repeatedEvidenceFrameCount: Int) throws -> String {
    let fixture: [String: Any] = [
        "fixtureID": "scene-snapshot-lod-synthetic-v1",
        "width": width,
        "height": height,
        "instanceCount": instanceCount,
        "subdivisions": subdivisions,
        "fullTrianglesPerMesh": fullTriangles,
        "coarseTrianglesPerMesh": coarseTriangles,
        "projectedErrorBudgetPixels": projectedErrorBudget,
        "geometricErrorMeters": geometricErrorMeters,
        "repeatedEvidenceFrameCount": repeatedEvidenceFrameCount,
        "surfaceColors": [[0.95, 0.04, 0.03], [0.03, 0.9, 0.06]],
        "projection": ["verticalFieldOfViewRadians": Double(Float.pi / 3),
                       "nearPlaneMeters": 0.1, "farPlaneMeters": 100.0],
        "views": [["id": 1, "cameraX": -0.05, "layerMask": 1],
                  ["id": 2, "cameraX": 0.05, "layerMask": 2]]
    ]
    return sceneSnapshotSHA256(try JSONSerialization.data(withJSONObject: fixture, options: [.sortedKeys]))
}

private func sceneSnapshotSHA256(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

/// Compares full submission with opt-in conservative per-view camera-frustum culling.
/// The same offscreen scene must produce byte-identical images before timings are collected.
func runSceneSnapshotCullingReport() throws {
    let width = 1280
    let height = 720
    let warmupCount = 5
    let sampleCount = 30
    let instanceTiers = [1_024, 4_096, 16_384]
    let horizontalExtent = 40.0
    let verticalExtent = 24.0
    let depth = 8.0
    let scale: Float = 0.2
    guard let device = MTLCreateSystemDefaultDevice() else { throw SceneSnapshotReferenceError.unavailable }
    guard let redMesh = makeTessellatedQuad(color: [0.95, 0.04, 0.03], subdivisions: 16),
          let greenMesh = makeTessellatedQuad(color: [0.03, 0.9, 0.06], subdivisions: 16) else {
        throw SceneSnapshotReferenceError.invalidFixture
    }

    let rendererBudget = SceneSnapshotRendererBudget(maximumMeshes: 2,
                                                     maximumInstances: instanceTiers.last!,
                                                     maximumResourceBytes: 8 * 1_024 * 1_024,
                                                     maximumDrawCalls: 2)!
    let renderer = try SceneSnapshotRenderer(
        device: device, color: .bgra8Unorm_srgb,
        meshes: [SceneRenderMesh(identifier: identifier(2), mesh: greenMesh),
                 SceneRenderMesh(identifier: identifier(7), mesh: redMesh)],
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

    print("Generic scene snapshot camera-frustum culling comparison (offscreen, synthetic)")
    print("Device: \(device.name); OS: \(ProcessInfo.processInfo.operatingSystemVersionString)")
    print("Resolution: \(width)x\(height); views: 2; warmup rounds: \(warmupCount); measured rounds/tier: \(sampleCount)")
    print("Instance tiers: \(instanceTiers.map { $0.formatted() }.joined(separator: ", ")); bounds: ±\(horizontalExtent)m × ±\(verticalExtent)m at \(depth)m; scale: \(scale)")
    print("Renderer logical bytes: \(renderer.logicalResourceByteCount); color/depth target allocated bytes: \(targetAllocatedBytes)")
    print("Triangles per registered mesh: \(redMesh.indices.count / 3)")
    print("Instances | path | visible/view | draws/view | CPU encode p50/p95 ms | GPU p50/p95/p99 ms | serial wall p50/p95 ms")

    for (tierIndex, instanceCount) in instanceTiers.enumerated() {
        let snapshot = try makeSnapshot(frameIdentifier: UInt64(30_000 + tierIndex),
                                        instanceCount: instanceCount, views: views,
                                        horizontalExtentMeters: horizontalExtent,
                                        verticalExtentMeters: verticalExtent,
                                        depthMeters: depth, instanceScale: scale)
        let start = ProcessInfo.processInfo.systemUptime
        guard let index = renderer.makeCameraIndex(snapshot: snapshot, viewIdentifier: views[0].identifier)
        else { throw SceneSnapshotReferenceError.invalidFixture }
        let build = (ProcessInfo.processInfo.systemUptime - start) * 1000
        print("Camera index build \(format(build)) ms, logical bytes including instances \(index.logicalByteCount)")
        enum Path: Int, CaseIterable { case full, culled, indexed }
        func render(_ path: Path, capture: Bool) throws -> SceneSnapshotSample {
            let sample = try submit(snapshot, renderer: renderer, colors: colors, depths: depths,
                                    passes: passes, readback: readback, capturePixels: capture,
                                    width: width, height: height, cameraFrustumCullingEnabled: path != .full,
                                    cameraIndex: path == .indexed ? index : nil)
            guard sample.redStatistics.usedCameraIndex == (path == .indexed),
                  sample.greenStatistics.usedCameraIndex == (path == .indexed) else {
                throw SceneSnapshotReferenceError.image("camera index path mismatch")
            }
            return sample
        }
        let fullImage = try render(.full, capture: true)
        let culledImage = try render(.culled, capture: true)
        let indexedImage = try render(.indexed, capture: true)
        let fullVisible = instanceCount / 2
        let redVisible = culledImage.redStatistics.submittedInstances
        let greenVisible = culledImage.greenStatistics.submittedInstances
        for candidate in [culledImage, indexedImage] {
            guard validCullingImage(fullImage, candidate, instanceCount: instanceCount,
                                    redVisible: redVisible, greenVisible: greenVisible,
                                    pixelBytesPerView: pixelBytesPerView) else {
                throw SceneSnapshotReferenceError.image("culling tier \(instanceCount) changed pixels, layers, or submissions")
            }
        }

        let paths = Path.allCases
        var samples = Array(repeating: [SceneSnapshotSample](), count: paths.count)
        for round in 0..<(warmupCount + sampleCount) {
            for offset in paths.indices {
                let path = paths[(round + offset) % paths.count]
                let result = try render(path, capture: false)
                guard validCullingStatistics(result, instanceCount: instanceCount,
                                             redVisible: path == .full ? fullVisible : redVisible,
                                             greenVisible: path == .full ? fullVisible : greenVisible,
                                             requiresReduction: path != .full) else {
                    throw SceneSnapshotReferenceError.image("culling tier \(instanceCount) counts changed during measurement")
                }
                if round >= warmupCount { samples[path.rawValue].append(result) }
            }
        }
        for path in paths {
            try printCullingComparisonSamples(String(describing: path), instanceCount: instanceCount,
                                               samples: samples[path.rawValue])
        }
    }
    print("Offscreen encode includes visibility queries. Index construction is separate. Display cadence and authored scenes remain untested.")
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
    // Never let a stale direct result satisfy the scheduled output comparison.
    let directOutputs = try makeTargetPair(device: device, format: .bgra8Unorm_srgb, width: width, height: height)
    let graphOutputs = try makeTargetPair(device: device, format: .bgra8Unorm_srgb, width: width, height: height)
    let initialReservation = aggregateTargetBudget.reservedByteCount
    let pixelBytesPerView = width * height * 4
    guard let readback = device.makeBuffer(length: pixelBytesPerView * 2, options: .storageModeShared),
          let graphReadback = device.makeBuffer(length: pixelBytesPerView * 2, options: .storageModeShared) else {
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
    for pass in directPasses + graphPasses {
        guard pass.colorAttachments[0].loadAction == .clear, pass.colorAttachments[0].storeAction == .store,
              pass.depthAttachment.loadAction == .clear, pass.depthAttachment.storeAction == .dontCare else {
            throw SceneSnapshotReferenceError.invalidFixture
        }
    }
    let colorBytes = pixelBytesPerView * graphTargets.count
    print("Both paths per sample: two opaque passes and two resolve copies. Logical bytes: attachment loads 0, color stores \(colorBytes), depth stores 0, copy reads/writes \(colorBytes)/\(colorBytes). Excludes readback and physical DRAM effects.")
    print("Instances | path | visible per view | draw calls per view | CPU encode p50/p95 ms | GPU p50/p95/p99 ms | serial wall p50/p95 ms")

    for (tierIndex, instanceCount) in instanceTiers.enumerated() {
        let snapshot = try makeSnapshot(frameIdentifier: UInt64(100 + tierIndex), instanceCount: instanceCount,
                                        views: views)
        let directImage = try submit(snapshot, renderer: renderer, colors: directColors, depths: directDepths,
                                     passes: directPasses, outputs: directOutputs, readback: readback, capturePixels: true,
                                     width: width, height: height)
        let graphImage = try submitGraph(snapshot, renderer: renderer, targets: graphTargets,
                                         passes: graphPasses, outputs: graphOutputs, readback: graphReadback, capturePixels: true,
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
                               passes: directPasses, outputs: directOutputs, readback: readback, capturePixels: false,
                               width: width, height: height)
                _ = try submitGraph(snapshot, renderer: renderer, targets: graphTargets,
                                    passes: graphPasses, outputs: graphOutputs, readback: graphReadback, capturePixels: false,
                                    width: width, height: height)
            } else {
                _ = try submitGraph(snapshot, renderer: renderer, targets: graphTargets,
                                    passes: graphPasses, outputs: graphOutputs, readback: graphReadback, capturePixels: false,
                                    width: width, height: height)
                _ = try submit(snapshot, renderer: renderer, colors: directColors, depths: directDepths,
                               passes: directPasses, outputs: directOutputs, readback: readback, capturePixels: false,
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
                                                passes: directPasses, outputs: directOutputs, readback: readback,
                                                capturePixels: false, width: width, height: height))
                graphSamples.append(try submitGraph(snapshot, renderer: renderer,
                                                    targets: graphTargets, passes: graphPasses, outputs: graphOutputs,
                                                    readback: graphReadback, capturePixels: false,
                                                    width: width, height: height))
            } else {
                graphSamples.append(try submitGraph(snapshot, renderer: renderer,
                                                    targets: graphTargets, passes: graphPasses, outputs: graphOutputs,
                                                    readback: graphReadback, capturePixels: false,
                                                    width: width, height: height))
                directSamples.append(try submit(snapshot, renderer: renderer,
                                                colors: directColors, depths: directDepths,
                                                passes: directPasses, outputs: directOutputs, readback: readback,
                                                capturePixels: false, width: width, height: height))
            }
        }
        guard aggregateTargetBudget.reservedByteCount == initialReservation,
              aggregateTargetBudget.peakReservedByteCount == initialReservation else {
            throw SceneSnapshotReferenceError.resource
        }
        try printComparisonSamples("direct", instanceCount: instanceCount, samples: directSamples)
        try printComparisonSamples("graph", instanceCount: instanceCount, samples: graphSamples)
    }
    print("This matched offscreen test does not measure resize hitches, display cadence, authored scenes, sustained thermals, or production performance.")
}

private func submit(_ snapshot: RenderSceneSnapshot, renderer: SceneSnapshotRenderer,
                    colors: [any MTLTexture], depths: [any MTLTexture], passes: [MTLRenderPassDescriptor],
                    outputs: [any MTLTexture]? = nil, readback: any MTLBuffer, capturePixels: Bool, width: Int, height: Int,
                    maximumProjectedErrorPixels: Float? = nil,
                    cameraFrustumCullingEnabled: Bool = false,
                    cameraIndex: SceneSnapshotCameraIndex? = nil) throws -> SceneSnapshotSample {
    let start = ProcessInfo.processInfo.systemUptime
    let frame = try renderer.beginFrame()
    let encodeStart = ProcessInfo.processInfo.systemUptime
    let red = try renderer.encode(snapshot: snapshot, viewIdentifier: identifier(1), layerMask: 1,
                                  pass: passes[0], frame: frame,
                                  maximumProjectedErrorPixels: maximumProjectedErrorPixels,
                                  cameraFrustumCullingEnabled: cameraFrustumCullingEnabled, cameraIndex: cameraIndex)
    let green = try renderer.encode(snapshot: snapshot, viewIdentifier: identifier(2), layerMask: 2,
                                    pass: passes[1], frame: frame,
                                    maximumProjectedErrorPixels: maximumProjectedErrorPixels,
                                    cameraFrustumCullingEnabled: cameraFrustumCullingEnabled, cameraIndex: cameraIndex)
    if let outputs {
        for index in 0..<2 {
            try frame.withBlitCommandEncoder { blit in
                blit.copy(from: colors[index], sourceSlice: 0, sourceLevel: 0,
                          sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                          sourceSize: MTLSize(width: width, height: height, depth: 1),
                          to: outputs[index], destinationSlice: 0, destinationLevel: 0,
                          destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
            }
        }
    }
    let encoded = ProcessInfo.processInfo.systemUptime
    if capturePixels {
        let rowBytes = width * 4
        try frame.withBlitCommandEncoder { blit in
            for index in 0..<2 {
                blit.copy(from: (outputs ?? colors)[index], sourceSlice: 0, sourceLevel: 0,
                          sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                          sourceSize: MTLSize(width: width, height: height, depth: 1),
                          to: readback, destinationOffset: index * rowBytes * height,
                          destinationBytesPerRow: rowBytes, destinationBytesPerImage: rowBytes * height)
            }
        }
    }
    try frame.submit()
    try frame.waitUntilCompleted()
    let finished = ProcessInfo.processInfo.systemUptime
    guard frame.status == .completed,
          frame.gpuStartTime.isFinite, frame.gpuEndTime.isFinite,
          frame.gpuStartTime > 0, frame.gpuEndTime > frame.gpuStartTime else {
        throw SceneSnapshotReferenceError.command(frame.error?.localizedDescription ?? "command did not complete")
    }
    var pixels: [UInt8]?
    if capturePixels {
        let bytes = readback.contents().assumingMemoryBound(to: UInt8.self)
        pixels = Array(UnsafeBufferPointer(start: bytes, count: width * height * 8))
    }
    return SceneSnapshotSample(frameIdentifier: snapshot.frameIdentifier, completed: true,
                               commandAndEncodeMilliseconds: (encoded - start) * 1000,
                               encodeMilliseconds: (encoded - encodeStart) * 1000,
                               wallMilliseconds: (finished - start) * 1000,
                               gpuMilliseconds: (frame.gpuEndTime - frame.gpuStartTime) * 1000,
                               redStatistics: red, greenStatistics: green, pixels: pixels)
}

private func submitGraph(_ snapshot: RenderSceneSnapshot, renderer: SceneSnapshotRenderer,
                         targets: [SceneSnapshotRenderTargetSet], passes: [MTLRenderPassDescriptor],
                         outputs: [any MTLTexture], readback: any MTLBuffer, capturePixels: Bool,
                         width: Int, height: Int) throws -> SceneSnapshotSample {
    let start = ProcessInfo.processInfo.systemUptime
    let frame = try renderer.beginFrame()
    let encodeStart = ProcessInfo.processInfo.systemUptime
    let red = try renderer.encodeScheduled(snapshot: snapshot, viewIdentifier: identifier(1), layerMask: 1,
                                  renderTargets: targets[0], pass: passes[0], frame: frame)
    let green = try renderer.encodeScheduled(snapshot: snapshot, viewIdentifier: identifier(2), layerMask: 2,
                                    renderTargets: targets[1], pass: passes[1], frame: frame)
    for index in 0..<2 {
        try renderer.encodeResolve(renderTargets: targets[index], to: outputs[index], frame: frame)
    }
    let encoded = ProcessInfo.processInfo.systemUptime
    if capturePixels {
        let rowBytes = width * 4
        try frame.withBlitCommandEncoder { blit in
            for index in 0..<2 {
                blit.copy(from: outputs[index], sourceSlice: 0, sourceLevel: 0,
                          sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                          sourceSize: MTLSize(width: width, height: height, depth: 1),
                          to: readback, destinationOffset: index * rowBytes * height,
                          destinationBytesPerRow: rowBytes, destinationBytesPerImage: rowBytes * height)
            }
        }
    }
    try frame.submit()
    try frame.waitUntilCompleted()
    let finished = ProcessInfo.processInfo.systemUptime
    guard frame.status == .completed,
          frame.gpuStartTime.isFinite, frame.gpuEndTime.isFinite,
          frame.gpuStartTime > 0, frame.gpuEndTime > frame.gpuStartTime else {
        throw SceneSnapshotReferenceError.command(frame.error?.localizedDescription ?? "command did not complete")
    }
    var pixels: [UInt8]?
    if capturePixels {
        let bytes = readback.contents().assumingMemoryBound(to: UInt8.self)
        pixels = Array(UnsafeBufferPointer(start: bytes, count: width * height * 8))
    }
    return SceneSnapshotSample(frameIdentifier: snapshot.frameIdentifier, completed: true,
                               commandAndEncodeMilliseconds: (encoded - start) * 1000,
                               encodeMilliseconds: (encoded - encodeStart) * 1000,
                               wallMilliseconds: (finished - start) * 1000,
                               gpuMilliseconds: (frame.gpuEndTime - frame.gpuStartTime) * 1000,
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
                          views: [SceneRenderView], horizontalExtentMeters: Double = 7,
                          verticalExtentMeters: Double = 4, depthMeters: Double = 8,
                          instanceScale: Float = 0.09) throws -> RenderSceneSnapshot {
    let gridSize = Int(Double(instanceCount).squareRoot())
    guard gridSize * gridSize == instanceCount, gridSize.isMultiple(of: 2),
          horizontalExtentMeters.isFinite, horizontalExtentMeters > 0,
          verticalExtentMeters.isFinite, verticalExtentMeters > 0,
          depthMeters.isFinite, depthMeters > 0,
          instanceScale.isFinite, instanceScale > 0 else {
        throw SceneSnapshotReferenceError.invalidFixture
    }
    var instances: [SceneRenderInstance] = []
    instances.reserveCapacity(instanceCount)
    for row in 0..<gridSize {
        for column in 0..<gridSize {
            let value = row * gridSize + column
            let x = -horizontalExtentMeters
                + 2 * horizontalExtentMeters * Double(column) / Double(gridSize - 1)
            let y = -verticalExtentMeters
                + 2 * verticalExtentMeters * Double(row) / Double(gridSize - 1)
            let position = WorldPosition(meters: [x, y, -depthMeters])!
            let pose = SceneRenderPose(position: position, orientation: .identity,
                                       scale: SIMD3<Float>(repeating: instanceScale))!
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

private func makeTessellatedQuad(color: SIMD3<Float>, subdivisions: Int) -> SceneMesh? {
    guard subdivisions > 0 else { return nil }
    let (side, sideOverflow) = subdivisions.addingReportingOverflow(1)
    let (vertexCount, vertexOverflow) = side.multipliedReportingOverflow(by: side)
    let (cellCount, cellOverflow) = subdivisions.multipliedReportingOverflow(by: subdivisions)
    let (indexCount, indexOverflow) = cellCount.multipliedReportingOverflow(by: 6)
    guard !sideOverflow, !vertexOverflow, !cellOverflow, !indexOverflow,
          vertexCount <= SceneMesh.vertexLimit, indexCount <= SceneMesh.indexLimit else { return nil }

    let normal = SIMD3<Float>(0, 0, 1)
    var vertices: [SceneMesh.Vertex] = []
    vertices.reserveCapacity(vertexCount)
    for row in 0..<side {
        for column in 0..<side {
            let u = Float(column) / Float(subdivisions)
            let v = Float(row) / Float(subdivisions)
            vertices.append(SceneMesh.Vertex(position: [-1 + 2 * u, -1 + 2 * v, 0],
                                             normal: normal, uv: SIMD2<Float>(u, v)))
        }
    }

    var indices: [UInt16] = []
    indices.reserveCapacity(indexCount)
    for row in 0..<subdivisions {
        for column in 0..<subdivisions {
            let bottomLeft = UInt16(row * side + column)
            let bottomRight = bottomLeft + 1
            let topLeft = UInt16((row + 1) * side + column)
            let topRight = topLeft + 1
            indices.append(contentsOf: [bottomLeft, bottomRight, topRight,
                                        bottomLeft, topRight, topLeft])
        }
    }

    let factors = SceneMesh.MetallicRoughness(metallic: 0, roughness: 0.8)!
    return SceneMesh(vertices: vertices, indices: indices, linearColor: color, metallicRoughness: factors)
}

private func validLODStatistics(_ sample: SceneSnapshotSample, instanceCount: Int,
                                expectedTriangles: Int) -> Bool {
    let visiblePerView = instanceCount / 2
    return sample.redStatistics.submittedInstances == visiblePerView
        && sample.greenStatistics.submittedInstances == visiblePerView
        && sample.redStatistics.submittedTriangles == expectedTriangles
        && sample.greenStatistics.submittedTriangles == expectedTriangles
        && sample.redStatistics.drawCalls == 1
        && sample.greenStatistics.drawCalls == 1
}

private func validLODImage(_ sample: SceneSnapshotSample, instanceCount: Int,
                           expectedTriangles: Int,
                           pixelBytesPerView: Int) -> Bool {
    guard let pixels = sample.pixels,
          validLODStatistics(sample, instanceCount: instanceCount,
                             expectedTriangles: expectedTriangles) else { return false }
    return countDominantPixels(pixels, offset: 0, count: pixelBytesPerView, channel: 2) > 100
        && countDominantPixels(pixels, offset: 0, count: pixelBytesPerView, channel: 1) == 0
        && countDominantPixels(pixels, offset: pixelBytesPerView, count: pixelBytesPerView, channel: 1) > 100
        && countDominantPixels(pixels, offset: pixelBytesPerView, count: pixelBytesPerView, channel: 2) == 0
}

private func validCullingStatistics(_ sample: SceneSnapshotSample, instanceCount: Int,
                                    redVisible: Int, greenVisible: Int,
                                    requiresReduction: Bool = false) -> Bool {
    let fullVisible = instanceCount / 2
    guard redVisible > 0, greenVisible > 0,
          redVisible <= fullVisible, greenVisible <= fullVisible,
          sample.redStatistics.submittedInstances == redVisible,
          sample.greenStatistics.submittedInstances == greenVisible,
          sample.redStatistics.drawCalls == 1,
          sample.greenStatistics.drawCalls == 1 else { return false }
    return !requiresReduction || (redVisible < fullVisible && greenVisible < fullVisible)
}

private func validCullingImage(_ full: SceneSnapshotSample, _ culled: SceneSnapshotSample,
                               instanceCount: Int, redVisible: Int, greenVisible: Int,
                               pixelBytesPerView: Int) -> Bool {
    guard let fullPixels = full.pixels, let culledPixels = culled.pixels,
          fullPixels == culledPixels,
          validCullingStatistics(full, instanceCount: instanceCount,
                                 redVisible: instanceCount / 2, greenVisible: instanceCount / 2),
          validCullingStatistics(culled, instanceCount: instanceCount,
                                 redVisible: redVisible, greenVisible: greenVisible,
                                 requiresReduction: true) else { return false }
    return countDominantPixels(culledPixels, offset: 0, count: pixelBytesPerView, channel: 2) > 100
        && countDominantPixels(culledPixels, offset: 0, count: pixelBytesPerView, channel: 1) == 0
        && countDominantPixels(culledPixels, offset: pixelBytesPerView, count: pixelBytesPerView, channel: 1) > 100
        && countDominantPixels(culledPixels, offset: pixelBytesPerView, count: pixelBytesPerView, channel: 2) == 0
}

private func printCullingComparisonSamples(_ path: String, instanceCount: Int,
                                           samples: [SceneSnapshotSample]) throws {
    guard let encode = FrameStatistics(milliseconds: samples.map(\.encodeMilliseconds)),
          let gpu = FrameStatistics(milliseconds: samples.map(\.gpuMilliseconds)),
          let wall = FrameStatistics(milliseconds: samples.map(\.wallMilliseconds)),
          let first = samples.first else {
        throw SceneSnapshotReferenceError.statistics
    }
    print("\(instanceCount.formatted()) | \(path) | \(first.redStatistics.submittedInstances.formatted())/\(first.greenStatistics.submittedInstances.formatted()) | \(first.redStatistics.drawCalls)/\(first.greenStatistics.drawCalls) | \(format(encode.medianMilliseconds))/\(format(encode.p95Milliseconds)) | \(format(gpu.medianMilliseconds))/\(format(gpu.p95Milliseconds))/\(format(gpu.p99Milliseconds)) | \(format(wall.medianMilliseconds))/\(format(wall.p95Milliseconds))")
}

private func printLODComparisonSamples(_ path: String, instanceCount: Int,
                                       samples: [SceneSnapshotSample]) throws {
    guard let encode = FrameStatistics(milliseconds: samples.map(\.encodeMilliseconds)),
          let gpu = FrameStatistics(milliseconds: samples.map(\.gpuMilliseconds)),
          let wall = FrameStatistics(milliseconds: samples.map(\.wallMilliseconds)) else {
        throw SceneSnapshotReferenceError.statistics
    }
    let sample = samples[0]
    print("\(instanceCount.formatted()) | \(path) | \(sample.redStatistics.submittedInstances.formatted())/\(sample.greenStatistics.submittedInstances.formatted()) | \(sample.redStatistics.drawCalls)/\(sample.greenStatistics.drawCalls) | \(sample.redStatistics.submittedTriangles.formatted())/\(sample.greenStatistics.submittedTriangles.formatted()) | \(format(encode.medianMilliseconds))/\(format(encode.p95Milliseconds)) | \(format(gpu.medianMilliseconds))/\(format(gpu.p95Milliseconds))/\(format(gpu.p99Milliseconds)) | \(format(wall.medianMilliseconds))/\(format(wall.p95Milliseconds))")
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
