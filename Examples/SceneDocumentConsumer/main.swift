import Foundation
import AegisCore
import AegisAssets
import AegisMetal
import CryptoKit
import Metal

private struct TechniqueExecutionEvidence: Encodable {
    let selectedTechniqueID: String
    let appliedTechniqueID: String
    let rendererObservedTechniqueID: String
    let selectionReason: String
    let redVisiblePixelCount: Int
    let greenVisiblePixelCount: Int
    let readbackSHA256: String
}

private struct ConsumerTechniqueEvidence: Encodable {
    let schemaVersion: Int
    let engineRevision: String
    let workloadID: String
    let fixtureID: String
    let fixtureSHA256: String
    let hardwareScopeID: String
    let evidenceScope: String
    let selected: TechniqueExecutionEvidence
    let fallback: TechniqueExecutionEvidence
    let fallbackReason: String
    let unavailableLODResourceRejected: Bool
}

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
    let techniqueEvidence: ConsumerTechniqueEvidence?

    static func unavailable() -> Self {
        Self(available: false, commandCompleted: false, device: nil,
             width: nil, height: nil, submittedInstances: nil, drawCalls: nil,
             geometryPixelCount: nil, imageChecksum: nil, targetAllocatedBytes: nil,
             techniqueEvidence: nil)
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
    let cookedAsset: CookedAssetReport
    let syntheticWorld: SyntheticWorldReport
    let render: FrameRenderReport
}

private struct PackEvidence: Encodable {
    let bytes: Int
    let sha256: String

    init(_ data: Data) {
        bytes = data.count
        sha256 = sha256Hex(data)
    }
}

private struct CookedAssetReport: Encodable {
    let schemaVersion = 1
    let fixtureID = "scene-document-room-corner-cook-v1"
    let engineRevision: String
    let source: PackEvidence
    let sceneSHA256: String
    let v5: PackEvidence
    let binary: PackEvidence
    let materialControl: PackEvidence
    let vertices: Int
    let triangles: Int
    let materialMap: [UInt16]
    let logicalBytes: Int
    let render: CookedAssetRenderReport?
}

private struct CookedAssetRenderReport: Encodable {
    let device: String
    let width: Int
    let height: Int
    let v5: CookedAssetFrame
    let binary: CookedAssetFrame
    let materialControl: CookedAssetFrame
    let controlChangedPixels: Int
    let resize: CookedAssetResizeReport
}

private struct CookedAssetResizeReport: Encodable {
    let width: Int
    let height: Int
    let v5: CookedAssetResizeRun
    let binary: CookedAssetResizeRun
    let offscreen: CookedAssetOffscreenReport
}

private struct CookedAssetOffscreenReport: Encodable {
    let evidenceScope = "synthetic"
    let physicalQualificationEligible = false
    let frames: [CookedAssetOffscreenFrame]
}

private struct CookedAssetOffscreenFrame: Encodable {
    let sequence: Int
    let width: Int
    let height: Int
    let cpuEncodeAndSubmitMilliseconds: Double
    let gpuCommandMilliseconds: Double
    let bgra8SHA256: String
    let rgba8SHA256: String
    let metalDeviceAllocatedBytesAfterCompletion: Int
}

private struct CookedAssetResizeRun: Encodable {
    let residentMeshLogicalBytes: Int
    let originalTargetHeapBytes: Int
    let resizedTargetHeapBytes: Int
    let overlapReservedTargetHeapBytes: Int
    let finalMeshLogicalBytes: Int
    let finalMeshLeaseCount: Int
    let finalReservedTargetHeapBytes: Int
    let frame: CookedAssetFrame
}

private struct CookedAssetFrame: Encodable {
    let drawCalls: Int
    let geometryPixelCount: Int
    let readbackSHA256: String

    init(_ capture: SnapshotReadback) {
        drawCalls = capture.statistics.drawCalls
        geometryPixelCount = capture.geometryPixelCount
        readbackSHA256 = sha256Hex(capture.pixels)
    }
}

private func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

private func rgba8SHA256(fromBGRA8 pixels: Data) -> String {
    var rgba = pixels
    rgba.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
        let channels = bytes.bindMemory(to: UInt8.self)
        for offset in stride(from: 0, to: channels.count, by: 4) {
            let blue = channels[offset]
            channels[offset] = channels[offset + 2]
            channels[offset + 2] = blue
        }
    }
    return sha256Hex(rgba)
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
    let windowRender: SyntheticWindowRenderReport?
}

private struct WindowFrameReport: Encodable {
    let segmentCenter: Int64
    let frustumCulling: Bool
    let inputInstances: Int
    let submittedInstances: Int
    let drawCalls: Int
    let geometryPixelCount: Int
    let readbackSHA256: String
}

private struct SyntheticWindowRenderReport: Encodable {
    let schemaVersion = 1
    let fixtureID = "scene-document-rebased-window-v1"
    let fixtureSHA256: String
    let engineRevision: String
    let device: String
    let width: Int
    let height: Int
    let frames: [WindowFrameReport]
}

private struct SnapshotReadback {
    let pixels: Data
    let geometryPixelCount: Int
    let statistics: SceneSnapshotRenderStatistics
    let targetAllocatedBytes: Int
    let offscreen: CookedAssetOffscreenFrame?
}

private struct LoadedSyntheticSector {
    let snapshot: RenderSceneSnapshot
    let assets: SceneMeshAssetCatalog
    let sourceByteCount: Int
    let logicalByteCount: Int
}

private enum SceneConsumerError: Error, CustomStringConvertible {
    case budget
    case commandFailed(String)
    case cookedAssetMismatch(String)
    case invalidSyntheticWorld
    case invalidWindowRender(String)
    case noVisibleGeometry
    case readback
    case invalidTechniqueEvidence

    var description: String {
        switch self {
        case .budget: "The bounded consumer render budget is invalid."
        case let .commandFailed(message): "The consumer Metal command did not complete: \(message)"
        case let .cookedAssetMismatch(message): "The cooked asset check failed: \(message)"
        case .invalidSyntheticWorld: "The bounded synthetic world consumer could not build a valid active snapshot."
        case let .invalidWindowRender(message): "The rebased world window render is invalid: \(message)"
        case .noVisibleGeometry: "The consumer frame completed without visible geometry pixels."
        case .readback: "Metal could not allocate or encode the consumer pixel readback."
        case .invalidTechniqueEvidence: "The candidate consumer technique selection did not match its Metal readback."
        }
    }
}

@main
enum SceneDocumentConsumer {
    private static let renderWidth = 320
    private static let renderHeight = 180

    static func main() {
        do {
            guard let source = Bundle.module.url(forResource: "scene-v1", withExtension: "json") else {
                throw SceneDocumentError.malformed
            }
            let sceneBytes = try Data(contentsOf: source)
            let document = try SceneDocument.decode(sceneBytes)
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

            let device = MTLCreateSystemDefaultDevice()
            let cookedAsset = try checkCookedAsset(document: document, sceneBytes: sceneBytes,
                                                   snapshot: snapshot, device: device)
            let syntheticWorld = try runSyntheticWorld(device: device)
            let render = try renderFrame(snapshot: snapshot, renderMeshes: renderMeshes, device: device)
            let report = SceneLoadReport(schemaVersion: 3,
                                         status: "completed",
                                         viewCount: snapshot.views.count,
                                         instanceCount: snapshot.instances.count,
                                         meshIdentifiers: catalog.assets.map { $0.identifier.rawValue },
                                         renderMeshCount: renderMeshes.count,
                                         vertexCounts: renderMeshes.map { $0.mesh.vertices.count },
                                         cookedAsset: cookedAsset,
                                         syntheticWorld: syntheticWorld,
                                         render: render)
            print(String(decoding: try JSONEncoder().encode(report), as: UTF8.self))
        } catch {
            FileHandle.standardError.write(Data("SCENE_DOCUMENT_ERROR: \(error)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    /// Game-owned policy fixture. Sector payloads are decoded on entry and released on exit.
    private static func runSyntheticWorld(device: (any MTLDevice)?) throws -> SyntheticWorldReport {
        let totalSegmentCount: Int64 = 1_000_000_000
        let segmentLengthMeters = 128.0
        let baseWorldXMeters = 1_000_000_000_000.0
        let visitedSegmentCenters: [Int64] = [0, 1, 2, 3, 50_000_000, 50_000_001,
                                             totalSegmentCount - 2, totalSegmentCount - 1]
        let referenceCenter: Int64 = 1
        let farCenter = totalSegmentCount - 2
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
        var referencePixels: Data?
        var windowFrames: [WindowFrameReport] = []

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

            if let device, centerSegment == referenceCenter || centerSegment == farCenter {
                guard let centerSector = activeSectors[centerSegment], snapshot.instances.count == maximumActiveSectors else {
                    throw SceneConsumerError.invalidSyntheticWorld
                }
                let meshes = centerSector.assets.assets.map { SceneRenderMesh(identifier: $0.identifier, mesh: $0.mesh) }
                // The offscreen neighbors should still be submitted in the reference control.
                let cullingModes = centerSegment == referenceCenter ? [false, true] : [true]
                for culling in cullingModes {
                    let capture = try captureSnapshot(snapshot, meshes: meshes, device: device, culling: culling)
                    let expectedSubmissions = culling ? 1 : maximumActiveSectors
                    let matchesReference = referencePixels == nil || referencePixels == capture.pixels
                    guard capture.statistics.submittedInstances == expectedSubmissions,
                          capture.statistics.drawCalls == 1, capture.geometryPixelCount > 0, matchesReference else {
                        throw SceneConsumerError.invalidWindowRender(
                            "segment \(centerSegment), culling \(culling), \(capture.statistics.submittedInstances) "
                            + "of \(expectedSubmissions) expected submissions, \(capture.statistics.drawCalls) draws, "
                            + "\(capture.geometryPixelCount) geometry pixels, reference match \(matchesReference)."
                        )
                    }
                    if referencePixels == nil { referencePixels = capture.pixels }
                    windowFrames.append(WindowFrameReport(
                        segmentCenter: centerSegment, frustumCulling: culling,
                        inputInstances: snapshot.instances.count,
                        submittedInstances: capture.statistics.submittedInstances,
                        drawCalls: capture.statistics.drawCalls, geometryPixelCount: capture.geometryPixelCount,
                        readbackSHA256: SHA256.hash(data: capture.pixels).map { String(format: "%02x", $0) }.joined()
                    ))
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
        let windowRender: SyntheticWindowRenderReport?
        if let device {
            let environment = ProcessInfo.processInfo.environment
            guard windowFrames.count == 3,
                  let revision = environment["AEGIS_ENGINE_REVISION"],
                  let fixtureSHA256 = environment["AEGIS_WORLD_WINDOW_FIXTURE_SHA256"] else {
                throw SceneConsumerError.invalidWindowRender("missing checkpoints or fixture metadata.")
            }
            windowRender = SyntheticWindowRenderReport(fixtureSHA256: fixtureSHA256, engineRevision: revision,
                                                       device: device.name, width: renderWidth, height: renderHeight,
                                                       frames: windowFrames)
        } else {
            windowRender = nil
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
            gameSelectedOriginsVerified: gameSelectedOriginsVerified,
            windowRender: windowRender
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

    private static func checkCookedAsset(document: SceneDocument, sceneBytes: Data, snapshot: RenderSceneSnapshot,
                                         device: (any MTLDevice)?) throws -> CookedAssetReport {
        let limit = 64 * 1_024
        guard let sourceURL = Bundle.module.url(forResource: "room-corner", withExtension: "gltf"),
              let revision = ProcessInfo.processInfo.environment["AEGIS_ENGINE_REVISION"],
              let budget = SceneMeshAssetCatalogBudget(maximumUniqueMeshes: 1, maximumAggregateSourceBytes: limit,
                                                      maximumAggregateLogicalBytes: limit) else {
            throw SceneConsumerError.cookedAssetMismatch("missing fixture or candidate metadata")
        }
        let source = try Data(contentsOf: sourceURL)
        guard source.count <= limit else { throw SceneConsumerError.budget }
        let v5 = try GLTFStaticMeshCompiler.compile(source)
        let binary = try GLTFStaticMeshCompiler.compileBinary(source)

        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent("aegis-cooked-\(UUID())", isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: directory) }

        func load(_ pack: Data, named name: String) throws -> SceneMeshAssetCatalog {
            let url = directory.appendingPathComponent(name)
            try pack.write(to: url, options: .withoutOverwriting)
            let catalog = try SceneMeshAssetCatalog.load(for: document, budget: budget) { identifier in
                identifier.rawValue == 9 ? url : nil
            }
            guard catalog.assets.count == 1, catalog.assets[0].identifier.rawValue == 9,
                  catalog.sourceByteCount == pack.count else {
                throw SceneConsumerError.cookedAssetMismatch("catalog did not resolve the expected pack")
            }
            return catalog
        }

        let reference = try load(v5, named: "room-corner.mesh.json")
        let cooked = try load(binary, named: "room-corner.agmesh")
        let mesh = reference.assets[0].mesh
        let materialMap = mesh.submeshes.map(\.material.rawValue)
        guard mesh.vertices.count == 12, mesh.indices.count == 18, mesh.materials.count == 2,
              materialMap == [0, 0, 1], mesh.submeshes.map(\.indexRange.count) == [6, 6, 6],
              let texture = mesh.materials[0].baseColor, mesh.materials[1].baseColor == texture,
              mesh.materials[0].linearColor != mesh.materials[1].linearColor else {
            throw SceneConsumerError.cookedAssetMismatch("source import lost the expected geometry or material mapping")
        }
        guard cooked.assets == reference.assets, cooked.logicalByteCount == reference.logicalByteCount else {
            throw SceneConsumerError.cookedAssetMismatch("binary catalog content differs from the V5 source import")
        }

        var materials = mesh.materials
        let original = materials[0]
        guard let recolored = SceneMesh.Material(handle: original.handle, linearColor: [1, 0, 1],
                                                  baseColor: original.baseColor,
                                                  metallicRoughness: original.metallicRoughness,
                                                  metallicRoughnessMap: original.metallicRoughnessMap,
                                                  normalMap: original.normalMap) else {
            throw SceneConsumerError.cookedAssetMismatch("invalid material control")
        }
        materials[0] = recolored
        guard let controlMesh = SceneMesh(vertices: mesh.vertices, indices: mesh.indices, materials: materials,
                                          submeshes: mesh.submeshes) else {
            throw SceneConsumerError.cookedAssetMismatch("invalid material control mesh")
        }
        let controlPack = try StaticMeshPack.encodeBinary(controlMesh)
        let control = try load(controlPack, named: "room-corner-material-control.agmesh")
        guard control.assets[0].mesh == controlMesh, control.assets != reference.assets else {
            throw SceneConsumerError.cookedAssetMismatch("valid binary material control did not differ in the catalog")
        }

        let render = try device.map { device in
            try renderCookedAsset(snapshot: snapshot, device: device, reference: reference, cooked: cooked, control: control)
        }
        return CookedAssetReport(engineRevision: revision, source: PackEvidence(source), sceneSHA256: sha256Hex(sceneBytes),
                                 v5: PackEvidence(v5), binary: PackEvidence(binary), materialControl: PackEvidence(controlPack),
                                 vertices: mesh.vertices.count, triangles: mesh.indices.count / 3,
                                 materialMap: materialMap, logicalBytes: cooked.logicalByteCount, render: render)
    }

    private static func renderCookedAsset(snapshot: RenderSceneSnapshot, device: any MTLDevice,
                                          reference: SceneMeshAssetCatalog, cooked: SceneMeshAssetCatalog,
                                          control: SceneMeshAssetCatalog) throws -> CookedAssetRenderReport {
        let meshLogicalBytes = reference.logicalByteCount
        guard let limits = ResourceResidencyBudgetLimits(
            maximumDecodePeakEstimatedBytes: 0, maximumStagingEstimatedBytes: 0,
            maximumResidentEstimatedBytes: meshLogicalBytes, maximumInFlightRetirementEstimatedBytes: 0,
            maximumTotalEstimatedBytes: meshLogicalBytes, maximumTotalLogicalBytes: meshLogicalBytes,
            maximumLiveLeaseCount: 1
        ) else { throw SceneConsumerError.budget }
        let meshBudget = ResourceResidencyBudget(limits: limits)
        let targetBudget = try SceneSnapshotRenderTargetResidencyBudget(maximumByteCount: 4 * 1_024 * 1_024)
        let resizedWidth = 256
        let resizedHeight = 144

        func validateFrame(_ result: SnapshotReadback) throws {
            guard result.statistics.drawCalls == 3, result.statistics.submittedInstances == 1,
                  result.geometryPixelCount > 0 else {
                throw SceneConsumerError.cookedAssetMismatch("expected three submitted submeshes and a nonempty readback")
            }
        }

        func renderAndResize(_ catalog: SceneMeshAssetCatalog, measureOffscreen: Bool = false) throws
        -> (original: SnapshotReadback, resized: SnapshotReadback, evidence: CookedAssetResizeRun) {
            guard meshBudget.snapshot.liveLeaseCount == 0, targetBudget.reservedByteCount == 0,
                  let estimate = ResourceResidencyEstimate(logicalByteCount: catalog.logicalByteCount,
                                                          estimatedByteCount: catalog.logicalByteCount) else {
                throw SceneConsumerError.cookedAssetMismatch("renderer session did not start from an empty budget")
            }
            // Charge the catalog's logical payload for this renderer registration, not device memory.
            let lease = try meshBudget.admit(estimate, to: .resident)
            weak var rendererOwner: SceneSnapshotRenderer? = nil
            let (original, resized, overlap) = try autoreleasepool {
                let meshes = catalog.assets.map { SceneRenderMesh(identifier: $0.identifier, mesh: $0.mesh) }
                let renderer = try makeSnapshotRenderer(snapshot, meshes: meshes, device: device, maximumDrawCalls: 3)
                rendererOwner = renderer
                var targets = try autoreleasepool {
                    try SceneSnapshotRenderTargetSet(device: device, colorPixelFormat: .bgra8Unorm_srgb,
                                                    width: renderWidth, height: renderHeight,
                                                    allocationBudgetBytes: targetBudget.maximumByteCount,
                                                    residencyBudget: targetBudget)
                }
                let original = try autoreleasepool {
                    try captureSnapshot(snapshot, renderer: renderer, targets: targets,
                                        diagnosticSequence: measureOffscreen ? 1 : nil)
                }
                guard targetBudget.reservedByteCount == original.targetAllocatedBytes else {
                    throw SceneConsumerError.cookedAssetMismatch("original render target reservation is inconsistent")
                }
                let smaller = try autoreleasepool { try targets.resized(width: resizedWidth, height: resizedHeight) }
                let overlap = targetBudget.reservedByteCount
                guard overlap == original.targetAllocatedBytes + smaller.allocatedByteCount else {
                    throw SceneConsumerError.cookedAssetMismatch("resize overlap did not charge both target generations")
                }
                targets = smaller
                guard targetBudget.reservedByteCount == smaller.allocatedByteCount else {
                    throw SceneConsumerError.cookedAssetMismatch("released original target remains reserved after resize")
                }
                let resized = try autoreleasepool {
                    try captureSnapshot(snapshot, renderer: renderer, targets: targets,
                                        diagnosticSequence: measureOffscreen ? 2 : nil)
                }
                return (original, resized, overlap)
            }
            try validateFrame(original)
            try validateFrame(resized)
            let residentBytes = meshBudget.snapshot.resident.logicalByteCount
            guard rendererOwner == nil, residentBytes == catalog.logicalByteCount, meshBudget.release(lease) else {
                throw SceneConsumerError.cookedAssetMismatch("renderer owner or mesh lease did not retire in order")
            }
            let finalMesh = meshBudget.snapshot
            let finalTargetBytes = targetBudget.reservedByteCount
            guard finalMesh.currentLogicalByteCount == 0, finalMesh.liveLeaseCount == 0, finalTargetBytes == 0 else {
                throw SceneConsumerError.cookedAssetMismatch("renderer teardown left a mesh or target reservation")
            }
            let evidence = CookedAssetResizeRun(residentMeshLogicalBytes: residentBytes,
                                                 originalTargetHeapBytes: original.targetAllocatedBytes,
                                                 resizedTargetHeapBytes: resized.targetAllocatedBytes,
                                                 overlapReservedTargetHeapBytes: overlap,
                                                 finalMeshLogicalBytes: finalMesh.currentLogicalByteCount,
                                                 finalMeshLeaseCount: finalMesh.liveLeaseCount,
                                                 finalReservedTargetHeapBytes: finalTargetBytes,
                                                 frame: CookedAssetFrame(resized))
            return (original, resized, evidence)
        }

        let v5Run = try renderAndResize(reference)
        let binaryRun = try renderAndResize(cooked, measureOffscreen: true)
        let v5Frame = v5Run.original
        let binaryFrame = binaryRun.original
        let controlMeshes = control.assets.map { SceneRenderMesh(identifier: $0.identifier, mesh: $0.mesh) }
        let controlFrame = try captureSnapshot(snapshot, meshes: controlMeshes, device: device, maximumDrawCalls: 3)
        try validateFrame(controlFrame)
        guard v5Frame.pixels == binaryFrame.pixels else {
            throw SceneConsumerError.cookedAssetMismatch("binary and V5 readbacks differ")
        }
        guard v5Run.resized.pixels == binaryRun.resized.pixels else {
            throw SceneConsumerError.cookedAssetMismatch("resized binary and V5 readbacks differ")
        }
        guard let originalObservation = binaryFrame.offscreen, let resizedObservation = binaryRun.resized.offscreen else {
            throw SceneConsumerError.cookedAssetMismatch("binary renderer did not record its offscreen frame sequence")
        }
        let changedPixels = stride(from: 0, to: v5Frame.pixels.count, by: 4).reduce(into: 0) { count, offset in
            let pixel = offset..<(offset + 4)
            if v5Frame.pixels[pixel] != controlFrame.pixels[pixel] { count += 1 }
        }
        guard changedPixels > 100 else {
            throw SceneConsumerError.cookedAssetMismatch("the material control changed only \(changedPixels) pixels")
        }
        let offscreen = CookedAssetOffscreenReport(frames: [originalObservation, resizedObservation])
        return CookedAssetRenderReport(device: device.name, width: renderWidth, height: renderHeight,
                                       v5: CookedAssetFrame(v5Frame), binary: CookedAssetFrame(binaryFrame),
                                       materialControl: CookedAssetFrame(controlFrame), controlChangedPixels: changedPixels,
                                       resize: CookedAssetResizeReport(width: resizedWidth, height: resizedHeight,
                                                                       v5: v5Run.evidence, binary: binaryRun.evidence,
                                                                       offscreen: offscreen))
    }

    private static func makeSnapshotRenderer(_ snapshot: RenderSceneSnapshot, meshes: [SceneRenderMesh],
                                             device: any MTLDevice, maximumDrawCalls: Int) throws -> SceneSnapshotRenderer {
        let rendererBudget = SceneSnapshotRendererBudget(
            maximumMeshes: meshes.count,
            maximumInstances: snapshot.instances.count,
            maximumResourceBytes: 4 * 1_024 * 1_024,
            maximumDrawCalls: maximumDrawCalls
        )
        guard let rendererBudget else { throw SceneConsumerError.budget }
        return try SceneSnapshotRenderer(device: device, color: .bgra8Unorm_srgb,
                                         meshes: meshes, budget: rendererBudget)
    }

    private static func captureSnapshot(_ snapshot: RenderSceneSnapshot, meshes: [SceneRenderMesh],
                                        device: any MTLDevice, culling: Bool = false,
                                        maximumDrawCalls: Int = 1) throws -> SnapshotReadback {
        let renderer = try makeSnapshotRenderer(snapshot, meshes: meshes, device: device, maximumDrawCalls: maximumDrawCalls)
        let targetBudget = try SceneSnapshotRenderTargetResidencyBudget(maximumByteCount: 4 * 1_024 * 1_024)
        let targets = try SceneSnapshotRenderTargetSet(
            device: device, colorPixelFormat: .bgra8Unorm_srgb,
            width: renderWidth, height: renderHeight,
            allocationBudgetBytes: 4 * 1_024 * 1_024,
            residencyBudget: targetBudget
        )
        return try captureSnapshot(snapshot, renderer: renderer, targets: targets, culling: culling)
    }

    private static func captureSnapshot(_ snapshot: RenderSceneSnapshot, renderer: SceneSnapshotRenderer,
                                        targets: SceneSnapshotRenderTargetSet, culling: Bool = false,
                                        diagnosticSequence: Int? = nil) throws -> SnapshotReadback {
        let width = targets.width
        let height = targets.height
        let bytesPerRow = width * MemoryLayout<UInt32>.stride
        let byteCount = bytesPerRow * height
        guard let readback = targets.device.makeBuffer(length: byteCount, options: .storageModeShared) else {
            throw SceneConsumerError.readback
        }
        let started = diagnosticSequence.map { _ in ProcessInfo.processInfo.systemUptime }
        let frame = try renderer.beginFrame()
        let statistics = try renderer.encode(snapshot: snapshot,
                                             viewIdentifier: snapshot.views[0].identifier,
                                             renderTargets: targets,
                                             frame: frame, cameraFrustumCullingEnabled: culling)
        try frame.withBlitCommandEncoder { blit in
            blit.copy(from: targets.colorTexture, sourceSlice: 0, sourceLevel: 0,
                      sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                      sourceSize: MTLSize(width: width, height: height, depth: 1),
                      to: readback, destinationOffset: 0,
                      destinationBytesPerRow: bytesPerRow, destinationBytesPerImage: byteCount)
        }
        try frame.submit()
        let submitted = started.map { _ in ProcessInfo.processInfo.systemUptime }
        try frame.waitUntilCompleted()
        guard frame.status == .completed else {
            throw SceneConsumerError.commandFailed(frame.error?.localizedDescription ?? "unknown Metal error")
        }

        let pixels = readback.contents().bindMemory(to: UInt8.self, capacity: byteCount)
        let image = Data(bytes: pixels, count: byteCount)
        let offscreen: CookedAssetOffscreenFrame?
        if let diagnosticSequence, let started, let submitted {
            let gpuStart = frame.gpuStartTime
            let gpuEnd = frame.gpuEndTime
            guard submitted > started, gpuStart.isFinite, gpuEnd.isFinite, gpuStart > 0, gpuEnd > gpuStart else {
                throw SceneConsumerError.cookedAssetMismatch("offscreen command timing is unavailable")
            }
            let metalBytes = targets.device.currentAllocatedSize
            offscreen = CookedAssetOffscreenFrame(sequence: diagnosticSequence, width: width, height: height,
                                                  cpuEncodeAndSubmitMilliseconds: (submitted - started) * 1_000,
                                                  gpuCommandMilliseconds: (gpuEnd - gpuStart) * 1_000,
                                                  bgra8SHA256: sha256Hex(image), rgba8SHA256: rgba8SHA256(fromBGRA8: image),
                                                  metalDeviceAllocatedBytesAfterCompletion: metalBytes)
        } else {
            offscreen = nil
        }
        var geometryPixelCount = 0
        for pixelIndex in stride(from: 0, to: byteCount, by: 4) {
            if pixels[pixelIndex] != 0 || pixels[pixelIndex + 1] != 0
                || pixels[pixelIndex + 2] != 0 || pixels[pixelIndex + 3] != 255 {
                geometryPixelCount += 1
            }
        }
        return SnapshotReadback(pixels: image,
                                geometryPixelCount: geometryPixelCount, statistics: statistics,
                                targetAllocatedBytes: targets.allocatedByteCount, offscreen: offscreen)
    }

    private static func renderFrame(snapshot: RenderSceneSnapshot, renderMeshes: [SceneRenderMesh],
                                    device: (any MTLDevice)?) throws -> FrameRenderReport {
        guard let device else { return .unavailable() }
        let capture = try captureSnapshot(snapshot, meshes: renderMeshes, device: device)
        guard capture.geometryPixelCount > 0,
              capture.statistics.submittedInstances == snapshot.instances.count,
              capture.statistics.drawCalls == 1 else {
            throw SceneConsumerError.noVisibleGeometry
        }
        var checksum: UInt64 = 14_695_981_039_346_656_037
        for byte in capture.pixels {
            checksum ^= UInt64(byte)
            checksum &*= 1_099_511_628_211
        }
        let rawChecksum = String(checksum, radix: 16)
        let paddedChecksum = String(repeating: "0", count: max(0, 16 - rawChecksum.count)) + rawChecksum
        let techniqueEvidence = try renderTechniqueEvidence(snapshot: snapshot,
                                                             sourceMesh: renderMeshes[0].mesh,
                                                             device: device,
                                                             width: renderWidth, height: renderHeight)
        return FrameRenderReport(available: true, commandCompleted: true, device: device.name,
                                 width: renderWidth, height: renderHeight,
                                 submittedInstances: capture.statistics.submittedInstances,
                                 drawCalls: capture.statistics.drawCalls,
                                 geometryPixelCount: capture.geometryPixelCount,
                                 imageChecksum: paddedChecksum, targetAllocatedBytes: capture.targetAllocatedBytes,
                                 techniqueEvidence: techniqueEvidence)
    }

    private static func renderTechniqueEvidence(snapshot: RenderSceneSnapshot, sourceMesh: SceneMesh,
                                                device: any MTLDevice, width: Int, height: Int)
        throws -> ConsumerTechniqueEvidence {
        let environment = ProcessInfo.processInfo.environment
        guard let revision = environment["AEGIS_ENGINE_REVISION"],
              revision.count == 40, revision.allSatisfy({ "0123456789abcdef".contains($0) }),
              let fixtureSHA256 = environment["AEGIS_CONSUMER_FIXTURE_SHA256"],
              fixtureSHA256.count == 64,
              fixtureSHA256.allSatisfy({ "0123456789abcdef".contains($0) }),
              sourceMesh.vertices.count == 3, sourceMesh.indices == [0, 1, 2],
              let baseMeshID = SceneRenderIdentifier(rawValue: 9),
              snapshot.instances.count == 1,
              snapshot.instances[0].meshIdentifier == baseMeshID,
              let fullID = SceneRenderIdentifier(rawValue: 9001),
              let coarseID = SceneRenderIdentifier(rawValue: 9002),
              let fullLevel = SceneRenderLODLevel(meshIdentifier: fullID, geometricErrorMeters: 0),
              let coarseLevel = SceneRenderLODLevel(meshIdentifier: coarseID, geometricErrorMeters: 0.001),
              let lodGroup = SceneRenderLODGroup(identifier: fullID, levels: [fullLevel, coarseLevel]),
              let budget = SceneRenderSnapshotBudget(maximumViews: snapshot.views.count,
                                                     maximumInstances: snapshot.instances.count,
                                                     maximumLogicalBytes: 1_024 * 1_024) else {
            throw SceneConsumerError.invalidTechniqueEvidence
        }

        let fullVertices = subdividedTriangle(sourceMesh.vertices)
        guard let fullMesh = SceneMesh(vertices: fullVertices,
                                       indices: [0, 3, 5, 3, 1, 4, 5, 4, 2, 3, 4, 5],
                                       linearColor: [0.95, 0.03, 0.02]),
              let coarseMesh = SceneMesh(vertices: sourceMesh.vertices,
                                         indices: [0, 1, 2], linearColor: [0.02, 0.9, 0.04]) else {
            throw SceneConsumerError.invalidTechniqueEvidence
        }
        let lodSnapshotInstances = snapshot.instances.map { instance in
            SceneRenderInstance(identifier: instance.identifier,
                                entityIdentifier: instance.entityIdentifier,
                                meshIdentifier: fullID,
                                previousPose: instance.previousPose,
                                currentPose: instance.currentPose,
                                visibilityMask: instance.visibilityMask)
        }
        guard let lodSnapshot = RenderSceneSnapshot(frameIdentifier: snapshot.frameIdentifier,
                                                    interpolationAlpha: snapshot.interpolationAlpha,
                                                    views: snapshot.views,
                                                    instances: lodSnapshotInstances,
                                                    budget: budget),
              let rendererBudget = SceneSnapshotRendererBudget(
                maximumMeshes: 2, maximumInstances: 1,
                maximumResourceBytes: 4 * 1_024 * 1_024, maximumDrawCalls: 1
              ) else {
            throw SceneConsumerError.invalidTechniqueEvidence
        }
        let lodRenderer = try SceneSnapshotRenderer(
            device: device, color: .bgra8Unorm_srgb,
            meshes: [SceneRenderMesh(identifier: fullID, mesh: fullMesh),
                     SceneRenderMesh(identifier: coarseID, mesh: coarseMesh)],
            budget: rendererBudget, lodGroups: [lodGroup]
        )
        let targetBudget = try SceneSnapshotRenderTargetResidencyBudget(maximumByteCount: 4 * 1_024 * 1_024)
        let targets = try SceneSnapshotRenderTargetSet(
            device: device, colorPixelFormat: .bgra8Unorm_srgb,
            width: width, height: height, allocationBudgetBytes: 4 * 1_024 * 1_024,
            residencyBudget: targetBudget
        )
        let workloadID = "scene.document.consumer.lod.synthetic.v1"
        let fullIDString = "scene.snapshot.full-detail"
        let lodIDString = "scene.snapshot.lod.screen-space"
        let fullTriangleCount = fullMesh.indices.count / 3
        let coarseTriangleCount = coarseMesh.indices.count / 3
        guard let fullMeasurement = TechniqueCatalog.Measurement(
            engineRevision: revision, workloadID: workloadID, hardwareScopeID: device.name,
            cost: Double(fullTriangleCount), benefit: 0
        ), let lodMeasurement = TechniqueCatalog.Measurement(
            engineRevision: revision, workloadID: workloadID, hardwareScopeID: device.name,
            cost: Double(coarseTriangleCount), benefit: Double(fullTriangleCount - coarseTriangleCount)
        ) else {
            throw SceneConsumerError.invalidTechniqueEvidence
        }
        let catalog = try TechniqueCatalog([
            .init(id: fullIDString, qualification: .qualified,
                  qualificationEvidence: fullMeasurement),
            .init(id: lodIDString, qualification: .qualified,
                  requiredDeviceFeatures: ["metal.offscreen-rendering"],
                  requiredResources: ["consumer-lod-levels", "consumer-offscreen-targets", "consumer-readback"],
                  qualificationEvidence: lodMeasurement, fallbackID: fullIDString)
        ])

        func selection(lodAvailable: Bool) -> TechniqueCatalog.Decision {
            catalog.select(
                preferences: [lodIDString, fullIDString],
                environment: TechniqueCatalog.Environment(
                    engineRevision: revision, workloadID: workloadID, hardwareScopeID: device.name,
                    apiAvailability: [:], deviceAvailability: .available,
                    deviceSupport: ["metal.offscreen-rendering": .supported],
                    commandQueueAvailability: .available,
                    resourceAvailability: [
                        "consumer-lod-levels": lodAvailable ? .available : .unavailable,
                        "consumer-offscreen-targets": .available,
                        "consumer-readback": .available
                    ]
                )
            )
        }

        func render(_ decision: TechniqueCatalog.Decision) throws -> TechniqueExecutionEvidence {
            guard let selectedID = decision.selectedID else { throw SceneConsumerError.invalidTechniqueEvidence }
            let appliedID = selectedID
            let maximumProjectedErrorPixels: Float? = selectedID == lodIDString ? 64 : nil
            let rowBytes = width * MemoryLayout<UInt32>.stride
            let byteCount = rowBytes * height
            guard let readback = device.makeBuffer(length: byteCount, options: .storageModeShared) else {
                throw SceneConsumerError.readback
            }
            let frame = try lodRenderer.beginFrame()
            let statistics = try lodRenderer.encode(
                snapshot: lodSnapshot, viewIdentifier: snapshot.views[0].identifier,
                renderTargets: targets, frame: frame,
                maximumProjectedErrorPixels: maximumProjectedErrorPixels
            )
            try frame.withBlitCommandEncoder { blit in
                blit.copy(from: targets.colorTexture, sourceSlice: 0, sourceLevel: 0,
                          sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                          sourceSize: MTLSize(width: width, height: height, depth: 1),
                          to: readback, destinationOffset: 0,
                          destinationBytesPerRow: rowBytes, destinationBytesPerImage: byteCount)
            }
            try frame.submit()
            try frame.waitUntilCompleted()
            guard frame.status == .completed, statistics.submittedInstances == 1,
                  statistics.drawCalls == 1 else {
                throw SceneConsumerError.invalidTechniqueEvidence
            }
            let pixels = Array(UnsafeBufferPointer(
                start: readback.contents().bindMemory(to: UInt8.self, capacity: byteCount), count: byteCount
            ))
            var redPixels = 0
            var greenPixels = 0
            for offset in stride(from: 0, to: byteCount, by: 4) {
                let blue = pixels[offset]
                let green = pixels[offset + 1]
                let red = pixels[offset + 2]
                if red > 32, Int(red) > Int(green) + 20, Int(red) > Int(blue) + 20 { redPixels += 1 }
                if green > 32, Int(green) > Int(red) + 20, Int(green) > Int(blue) + 20 { greenPixels += 1 }
            }
            let observedID: String?
            if redPixels > 100, greenPixels == 0 { observedID = fullIDString }
            else if greenPixels > 100, redPixels == 0 { observedID = lodIDString }
            else { observedID = nil }
            guard observedID == selectedID else { throw SceneConsumerError.invalidTechniqueEvidence }
            let readbackSHA256 = SHA256.hash(data: Data(pixels))
                .map { String(format: "%02x", Int($0)) }.joined()
            return TechniqueExecutionEvidence(selectedTechniqueID: selectedID,
                                              appliedTechniqueID: appliedID,
                                              rendererObservedTechniqueID: observedID!,
                                              selectionReason: decision.reason.rawValue,
                                              redVisiblePixelCount: redPixels,
                                              greenVisiblePixelCount: greenPixels,
                                              readbackSHA256: readbackSHA256)
        }

        let selectedDecision = selection(lodAvailable: true)
        guard selectedDecision.selectedID == lodIDString else { throw SceneConsumerError.invalidTechniqueEvidence }
        let selected = try render(selectedDecision)
        let fallbackDecision = selection(lodAvailable: false)
        guard fallbackDecision.selectedID == fullIDString,
              fallbackDecision.rejections.contains(.unavailableResource("consumer-lod-levels", .unavailable)) else {
            throw SceneConsumerError.invalidTechniqueEvidence
        }
        let fallback = try render(fallbackDecision)
        return ConsumerTechniqueEvidence(schemaVersion: 1, engineRevision: revision,
                                         workloadID: workloadID,
                                         fixtureID: "scene-document-consumer-lod-v1",
                                         fixtureSHA256: fixtureSHA256, hardwareScopeID: device.name,
                                         evidenceScope: "engine_owned_synthetic_candidate_consumer",
                                         selected: selected, fallback: fallback,
                                         fallbackReason: fallbackDecision.reason.rawValue,
                                         unavailableLODResourceRejected: true)
    }

    private static func subdividedTriangle(_ vertices: [SceneMesh.Vertex]) -> [SceneMesh.Vertex] {
        func midpoint(_ lhs: SceneMesh.Vertex, _ rhs: SceneMesh.Vertex) -> SceneMesh.Vertex {
            SceneMesh.Vertex(position: (lhs.position + rhs.position) * 0.5,
                              normal: lhs.normal, uv: (lhs.uv + rhs.uv) * 0.5)
        }
        let a = vertices[0], b = vertices[1], c = vertices[2]
        return [a, b, c, midpoint(a, b), midpoint(b, c), midpoint(c, a)]
    }
}
