import Foundation
import AegisCore
import AegisAssets
import AegisMetal
import Metal

private struct FrameRenderReport: Encodable {
    let available: Bool
    let commandCompleted: Bool
    let device: String?
    let width: Int?
    let height: Int?
    let submittedInstances: Int?
    let drawCalls: Int?
    let geometryPixelCount: Int?
    let imageChecksum: String?
    let targetAllocatedBytes: Int?

    static func unavailable() -> Self {
        Self(available: false, commandCompleted: false, device: nil,
             width: nil, height: nil, submittedInstances: nil, drawCalls: nil,
             geometryPixelCount: nil, imageChecksum: nil, targetAllocatedBytes: nil)
    }
}

private struct SceneLoadReport: Encodable {
    let schemaVersion: Int
    let status: String
    let viewCount: Int
    let instanceCount: Int
    let meshIdentifiers: [UInt64]
    let renderMeshCount: Int
    let vertexCounts: [Int]
    let syntheticWorld: SyntheticWorldReport
    let render: FrameRenderReport
}

private struct SyntheticWorldReport: Encodable {
    let totalSegmentCount: Int64
    let segmentLengthMeters: Double
    let worldExtentMeters: Double
    let visitedSegmentCenters: [Int64]
    let maximumActiveSectors: Int
    let maximumActiveInstances: Int
    let maximumSnapshotLogicalBytes: Int
    let maximumActiveSourceBytes: Int
    let activeSourceByteBudget: Int
    let maximumActiveLogicalBytes: Int
    let activeLogicalByteBudget: Int
    let sectorLoads: Int
    let sectorUnloads: Int
    let adjacentActiveSectorsVerified: Bool
    let gameSelectedOriginsVerified: Bool
}

private struct LoadedSyntheticSector {
    let snapshot: RenderSceneSnapshot
    let assets: SceneMeshAssetCatalog
    let sourceByteCount: Int
    let logicalByteCount: Int
}

private enum SceneConsumerError: Error, CustomStringConvertible {
    case budget
    case commandBuffer
    case commandFailed(String)
    case invalidSyntheticWorld
    case noVisibleGeometry
    case readback

    var description: String {
        switch self {
        case .budget: "The bounded consumer render budget is invalid."
        case .commandBuffer: "Metal could not create the consumer command buffer."
        case let .commandFailed(message): "The consumer Metal command did not complete: \(message)"
        case .invalidSyntheticWorld: "The bounded synthetic world consumer could not build a valid active snapshot."
        case .noVisibleGeometry: "The consumer frame completed without visible geometry pixels."
        case .readback: "Metal could not allocate or encode the consumer pixel readback."
        }
    }
}

@main
enum SceneDocumentConsumer {
    static func main() {
        do {
            guard let source = Bundle.module.url(forResource: "scene-v1", withExtension: "json") else {
                throw SceneDocumentError.malformed
            }
            let document = try SceneDocument.decode(Data(contentsOf: source))
            let catalog = try SceneMeshAssetCatalog.load(for: document, resolveURL: { identifier in
                guard identifier.rawValue == 9 else { return nil }
                return Bundle.module.url(forResource: "mesh-9", withExtension: "json")
            })
            guard let snapshot = document.makeSnapshot(frameIdentifier: 1),
                  snapshot.views.count == 1,
                  snapshot.instances.count == 1,
                  snapshot.instances[0].localPosition(in: snapshot.views[0], at: 0) != nil else {
                throw SceneDocumentError.invalidScene
            }
            let renderMeshes = catalog.assets.map {
                SceneRenderMesh(identifier: $0.identifier, mesh: $0.mesh)
            }
            guard renderMeshes.count == 1, renderMeshes[0].mesh.vertices.count == 3 else {
                throw SceneMeshAssetCatalogError.missingAsset(9)
            }

            let syntheticWorld = try runSyntheticWorld()
            let render = try renderFrame(snapshot: snapshot, renderMeshes: renderMeshes)
            let report = SceneLoadReport(schemaVersion: 2,
                                         status: "completed",
                                         viewCount: snapshot.views.count,
                                         instanceCount: snapshot.instances.count,
                                         meshIdentifiers: catalog.assets.map { $0.identifier.rawValue },
                                         renderMeshCount: renderMeshes.count,
                                         vertexCounts: renderMeshes.map { $0.mesh.vertices.count },
                                         syntheticWorld: syntheticWorld,
                                         render: render)
            print(String(decoding: try JSONEncoder().encode(report), as: UTF8.self))
        } catch {
            FileHandle.standardError.write(Data("SCENE_DOCUMENT_ERROR: \(error)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    /// Game-owned policy fixture. Sector payloads are decoded on entry and released on exit.
    private static func runSyntheticWorld() throws -> SyntheticWorldReport {
        let totalSegmentCount: Int64 = 1_000_000_000
        let segmentLengthMeters = 128.0
        let baseWorldXMeters = 1_000_000_000_000.0
        let visitedSegmentCenters: [Int64] = [0, 1, 2, 3, 50_000_000, 50_000_001,
                                             totalSegmentCount - 2, totalSegmentCount - 1]
        let maximumActiveSectors = 3
        let maximumPerSectorSourceBytes = 64 * 1_024
        let activeSourceByteBudget = maximumActiveSectors * maximumPerSectorSourceBytes
        let maximumPerSectorLogicalBytes = 1 * 1_024 * 1_024
        let activeLogicalByteBudget = maximumActiveSectors * maximumPerSectorLogicalBytes
        guard let sceneURL = Bundle.module.url(forResource: "scene-v1", withExtension: "json"),
              let meshURL = Bundle.module.url(forResource: "mesh-9", withExtension: "json") else {
            throw SceneConsumerError.invalidSyntheticWorld
        }

        var activeSectors: [Int64: LoadedSyntheticSector] = [:]
        var maximumActiveInstances = 0
        var maximumSnapshotLogicalBytes = 0
        var maximumActiveSourceBytes = 0
        var maximumActiveLogicalBytes = 0
        var sectorLoads = 0
        var sectorUnloads = 0
        var adjacentActiveSectorsVerified = true
        var gameSelectedOriginsVerified = true

        for (frameIndex, centerSegment) in visitedSegmentCenters.enumerated() {
            let firstSegment = max(0, centerSegment - 1)
            let lastSegment = min(totalSegmentCount - 1, centerSegment + 1)
            let activeSegments = Array(firstSegment...lastSegment)
            let targetSegments = Set(activeSegments)
            guard activeSegments.count <= maximumActiveSectors,
                  targetSegments.count == activeSegments.count else {
                throw SceneConsumerError.invalidSyntheticWorld
            }
            adjacentActiveSectorsVerified = adjacentActiveSectorsVerified
                && zip(activeSegments, activeSegments.dropFirst()).allSatisfy { $1 == $0 + 1 }

            // Evict first, then admit within the active sector and byte reservations.
            for segment in activeSectors.keys.filter({ !targetSegments.contains($0) }).sorted() {
                activeSectors.removeValue(forKey: segment)
                sectorUnloads += 1
            }
            for segment in activeSegments where activeSectors[segment] == nil {
                let activeSourceBytes = activeSectors.values.reduce(0) { $0 + $1.sourceByteCount }
                let activeLogicalBytes = activeSectors.values.reduce(0) { $0 + $1.logicalByteCount }
                let (reservedSourceBytes, sourceOverflow) = activeSourceBytes.addingReportingOverflow(
                    maximumPerSectorSourceBytes)
                let (reservedLogicalBytes, logicalOverflow) = activeLogicalBytes.addingReportingOverflow(
                    maximumPerSectorLogicalBytes)
                guard activeSectors.count < maximumActiveSectors,
                      !sourceOverflow, reservedSourceBytes <= activeSourceByteBudget,
                      !logicalOverflow, reservedLogicalBytes <= activeLogicalByteBudget else {
                    throw SceneConsumerError.invalidSyntheticWorld
                }

                let sector = try loadSyntheticSector(sceneURL: sceneURL, meshURL: meshURL,
                                                     maximumSourceBytes: maximumPerSectorSourceBytes,
                                                     maximumLogicalBytes: maximumPerSectorLogicalBytes)
                let (combinedSourceBytes, combinedSourceOverflow) =
                    activeSourceBytes.addingReportingOverflow(sector.sourceByteCount)
                let (combinedLogicalBytes, combinedLogicalOverflow) =
                    activeLogicalBytes.addingReportingOverflow(sector.logicalByteCount)
                guard !combinedSourceOverflow, combinedSourceBytes <= activeSourceByteBudget,
                      !combinedLogicalOverflow, combinedLogicalBytes <= activeLogicalByteBudget else {
                    throw SceneConsumerError.invalidSyntheticWorld
                }
                activeSectors[segment] = sector
                sectorLoads += 1
            }
            guard activeSectors.count == activeSegments.count,
                  activeSegments.allSatisfy({ activeSectors[$0] != nil }) else {
                throw SceneConsumerError.invalidSyntheticWorld
            }

            let centerX = baseWorldXMeters + (Double(centerSegment) + 0.5) * segmentLengthMeters
            guard let origin = WorldPosition(meters: [centerX, 0, 0]),
                  let cameraOrientation = SceneRenderOrientation(xyzw: [0, 0, 0, 1]),
                  let projection = ScenePerspectiveProjection(verticalFieldOfViewRadians: .pi / 3,
                                                              aspectRatio: 16.0 / 9.0,
                                                              nearPlaneMeters: 0.1,
                                                              farPlaneMeters: 1_000),
                  let viewID = SceneRenderIdentifier(rawValue: UInt64(frameIndex + 1)),
                  let view = SceneRenderView(
                    identifier: viewID,
                    previousCameraPose: SceneCameraPose(position: origin, orientation: cameraOrientation),
                    currentCameraPose: SceneCameraPose(position: origin, orientation: cameraOrientation),
                    projection: projection,
                    worldOrigin: origin,
                    maximumAxisOffsetMeters: 256
                  ) else {
                throw SceneConsumerError.invalidSyntheticWorld
            }

            let instances = try activeSegments.map { segment -> SceneRenderInstance in
                guard let sector = activeSectors[segment],
                      let templateView = sector.snapshot.views.first,
                      let template = sector.snapshot.instances.first,
                      let local = template.localPosition(in: templateView, at: 0),
                      let sectorPosition = WorldPosition(meters: [
                        baseWorldXMeters + (Double(segment) + 0.5) * segmentLengthMeters,
                        0, 0
                      ]),
                      let position = sectorPosition.offset(by: SIMD3(Double(local.x),
                                                                     Double(local.y),
                                                                     Double(local.z))),
                      let pose = SceneRenderPose(position: position,
                                                 orientation: template.currentPose.orientation,
                                                 scale: template.currentPose.scale),
                      let identifier = SceneRenderIdentifier(rawValue: UInt64(segment + 1)) else {
                    throw SceneConsumerError.invalidSyntheticWorld
                }
                return SceneRenderInstance(identifier: identifier,
                                           entityIdentifier: identifier,
                                           meshIdentifier: template.meshIdentifier,
                                           previousPose: pose,
                                           currentPose: pose,
                                           visibilityMask: template.visibilityMask)
            }
            guard let budget = SceneRenderSnapshotBudget(maximumViews: 1,
                                                         maximumInstances: maximumActiveSectors,
                                                         maximumLogicalBytes: 1_048_576),
                  let snapshot = RenderSceneSnapshot(frameIdentifier: UInt64(frameIndex + 1),
                                                     interpolationAlpha: 0,
                                                     views: [view],
                                                     instances: instances,
                                                     budget: budget) else {
                throw SceneConsumerError.invalidSyntheticWorld
            }

            for (segment, instance) in zip(activeSegments, snapshot.instances) {
                let expectedOffset = Float(Double(segment - centerSegment) * segmentLengthMeters)
                guard let local = instance.localPosition(in: view, at: snapshot.interpolationAlpha),
                      abs(local.x - expectedOffset) <= 0.0001,
                      local.y == 0, local.z == -3 else {
                    gameSelectedOriginsVerified = false
                    throw SceneConsumerError.invalidSyntheticWorld
                }
            }

            let activeSourceBytes = activeSectors.values.reduce(0) { $0 + $1.sourceByteCount }
            let activeLogicalBytes = activeSectors.values.reduce(0) { $0 + $1.logicalByteCount }
            guard activeSourceBytes <= activeSourceByteBudget,
                  activeLogicalBytes <= activeLogicalByteBudget else {
                throw SceneConsumerError.invalidSyntheticWorld
            }
            maximumActiveInstances = max(maximumActiveInstances, snapshot.instances.count)
            maximumSnapshotLogicalBytes = max(maximumSnapshotLogicalBytes, snapshot.logicalElementByteCount)
            maximumActiveSourceBytes = max(maximumActiveSourceBytes, activeSourceBytes)
            maximumActiveLogicalBytes = max(maximumActiveLogicalBytes, activeLogicalBytes)
        }

        guard adjacentActiveSectorsVerified, gameSelectedOriginsVerified,
              maximumActiveInstances <= maximumActiveSectors,
              sectorLoads > 0, sectorUnloads > 0,
              !activeSectors.isEmpty else {
            throw SceneConsumerError.invalidSyntheticWorld
        }
        sectorUnloads += activeSectors.count
        activeSectors.removeAll(keepingCapacity: false)
        guard activeSectors.isEmpty, sectorLoads == sectorUnloads else {
            throw SceneConsumerError.invalidSyntheticWorld
        }
        return SyntheticWorldReport(
            totalSegmentCount: totalSegmentCount,
            segmentLengthMeters: segmentLengthMeters,
            worldExtentMeters: Double(totalSegmentCount) * segmentLengthMeters,
            visitedSegmentCenters: visitedSegmentCenters,
            maximumActiveSectors: maximumActiveSectors,
            maximumActiveInstances: maximumActiveInstances,
            maximumSnapshotLogicalBytes: maximumSnapshotLogicalBytes,
            maximumActiveSourceBytes: maximumActiveSourceBytes,
            activeSourceByteBudget: activeSourceByteBudget,
            maximumActiveLogicalBytes: maximumActiveLogicalBytes,
            activeLogicalByteBudget: activeLogicalByteBudget,
            sectorLoads: sectorLoads,
            sectorUnloads: sectorUnloads,
            adjacentActiveSectorsVerified: adjacentActiveSectorsVerified,
            gameSelectedOriginsVerified: gameSelectedOriginsVerified
        )
    }

    private static func loadSyntheticSector(sceneURL: URL, meshURL: URL,
                                            maximumSourceBytes: Int,
                                            maximumLogicalBytes: Int) throws -> LoadedSyntheticSector {
        let fileValues = try sceneURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard fileValues.isRegularFile == true,
              let fileSize = fileValues.fileSize,
              fileSize > 0, fileSize <= maximumSourceBytes else {
            throw SceneConsumerError.invalidSyntheticWorld
        }
        let source = try Data(contentsOf: sceneURL)
        guard source.count == fileSize, source.count <= maximumSourceBytes else {
            throw SceneConsumerError.invalidSyntheticWorld
        }
        let document = try SceneDocument.decode(source)
        guard let snapshot = document.makeSnapshot(frameIdentifier: 0),
              snapshot.views.count == 1,
              snapshot.instances.count == 1,
              snapshot.instances[0].localPosition(in: snapshot.views[0], at: 0) != nil else {
            throw SceneConsumerError.invalidSyntheticWorld
        }

        let (assetSourceBudget, sourceBudgetOverflow) =
            maximumSourceBytes.subtractingReportingOverflow(source.count)
        let (assetLogicalBudget, logicalBudgetOverflow) =
            maximumLogicalBytes.subtractingReportingOverflow(snapshot.logicalElementByteCount)
        guard !sourceBudgetOverflow, assetSourceBudget > 0,
              !logicalBudgetOverflow, assetLogicalBudget > 0,
              let catalogBudget = SceneMeshAssetCatalogBudget(
                maximumUniqueMeshes: 1,
                maximumAggregateSourceBytes: assetSourceBudget,
                maximumAggregateLogicalBytes: assetLogicalBudget
              ) else {
            throw SceneConsumerError.invalidSyntheticWorld
        }
        let catalog = try SceneMeshAssetCatalog.load(for: document, budget: catalogBudget) { identifier in
            guard identifier.rawValue == 9 else { return nil }
            return meshURL
        }
        let (sourceBytes, sourceOverflow) = source.count.addingReportingOverflow(catalog.sourceByteCount)
        let (logicalBytes, logicalOverflow) = snapshot.logicalElementByteCount
            .addingReportingOverflow(catalog.logicalByteCount)
        guard !sourceOverflow, sourceBytes <= maximumSourceBytes,
              !logicalOverflow, logicalBytes <= maximumLogicalBytes else {
            throw SceneConsumerError.invalidSyntheticWorld
        }
        return LoadedSyntheticSector(snapshot: snapshot,
                                     assets: catalog,
                                     sourceByteCount: sourceBytes,
                                     logicalByteCount: logicalBytes)
    }

    private static func renderFrame(snapshot: RenderSceneSnapshot,
                                    renderMeshes: [SceneRenderMesh]) throws -> FrameRenderReport {
        guard let device = MTLCreateSystemDefaultDevice() else { return .unavailable() }
        let width = 320
        let height = 180
        let colorFormat: MTLPixelFormat = .bgra8Unorm_srgb
        let rendererBudget = SceneSnapshotRendererBudget(
            maximumMeshes: renderMeshes.count,
            maximumInstances: snapshot.instances.count,
            maximumResourceBytes: 4 * 1_024 * 1_024,
            maximumDrawCalls: 1
        )
        guard let rendererBudget else { throw SceneConsumerError.budget }
        let renderer = try SceneSnapshotRenderer(device: device, color: colorFormat,
                                                 meshes: renderMeshes, budget: rendererBudget)
        let targetBudget = try SceneSnapshotRenderTargetResidencyBudget(maximumByteCount: 4 * 1_024 * 1_024)
        let targets = try SceneSnapshotRenderTargetSet(
            device: device, colorPixelFormat: colorFormat,
            width: width, height: height,
            allocationBudgetBytes: 4 * 1_024 * 1_024,
            residencyBudget: targetBudget
        )
        let bytesPerRow = width * MemoryLayout<UInt32>.stride
        let byteCount = bytesPerRow * height
        guard let readback = device.makeBuffer(length: byteCount, options: .storageModeShared) else {
            throw SceneConsumerError.readback
        }
        guard let command = renderer.queue.makeCommandBuffer() else { throw SceneConsumerError.commandBuffer }
        let statistics = try renderer.encode(snapshot: snapshot,
                                             viewIdentifier: snapshot.views[0].identifier,
                                             renderTargets: targets,
                                             command: command)
        guard let blit = command.makeBlitCommandEncoder() else { throw SceneConsumerError.readback }
        blit.copy(from: targets.colorTexture, sourceSlice: 0, sourceLevel: 0,
                  sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: width, height: height, depth: 1),
                  to: readback, destinationOffset: 0,
                  destinationBytesPerRow: bytesPerRow, destinationBytesPerImage: byteCount)
        blit.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        guard command.status == .completed else {
            throw SceneConsumerError.commandFailed(command.error?.localizedDescription ?? "unknown Metal error")
        }

        let pixels = readback.contents().bindMemory(to: UInt8.self, capacity: byteCount)
        var geometryPixelCount = 0
        var checksum: UInt64 = 14_695_981_039_346_656_037
        for byteIndex in 0..<byteCount {
            checksum ^= UInt64(pixels[byteIndex])
            checksum &*= 1_099_511_628_211
        }
        for pixelIndex in stride(from: 0, to: byteCount, by: 4) {
            if pixels[pixelIndex] != 0 || pixels[pixelIndex + 1] != 0
                || pixels[pixelIndex + 2] != 0 || pixels[pixelIndex + 3] != 255 {
                geometryPixelCount += 1
            }
        }
        guard geometryPixelCount > 0,
              statistics.submittedInstances == snapshot.instances.count,
              statistics.drawCalls == 1 else {
            throw SceneConsumerError.noVisibleGeometry
        }
        let rawChecksum = String(checksum, radix: 16)
        let paddedChecksum = String(repeating: "0", count: max(0, 16 - rawChecksum.count)) + rawChecksum
        return FrameRenderReport(available: true, commandCompleted: true, device: device.name,
                                 width: width, height: height,
                                 submittedInstances: statistics.submittedInstances,
                                 drawCalls: statistics.drawCalls,
                                 geometryPixelCount: geometryPixelCount,
                                 imageChecksum: paddedChecksum,
                                 targetAllocatedBytes: targets.allocatedByteCount)
    }
}
