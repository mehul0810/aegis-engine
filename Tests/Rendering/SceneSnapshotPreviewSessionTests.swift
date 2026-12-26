import AegisCore
import AegisMetal
import Foundation
import Metal
import XCTest

@MainActor
final class SceneSnapshotPreviewSessionTests: XCTestCase {
    private func mesh(_ color: SIMD3<Float>) throws -> SceneMesh {
        try XCTUnwrap(SceneMesh(vertices: [
            .init(position: [-1, -1, 0], normal: [0, 0, 1]),
            .init(position: [1, -1, 0], normal: [0, 0, 1]),
            .init(position: [0, 1, 0], normal: [0, 0, 1])
        ], indices: [0, 1, 2], linearColor: color))
    }

    private func ledger(_ bytes: Int) throws -> ResourceResidencyBudget {
        ResourceResidencyBudget(limits: try XCTUnwrap(ResourceResidencyBudgetLimits(
            maximumDecodePeakEstimatedBytes: 0, maximumStagingEstimatedBytes: 0,
            maximumResidentEstimatedBytes: bytes, maximumInFlightRetirementEstimatedBytes: 0,
            maximumTotalEstimatedBytes: bytes, maximumTotalLogicalBytes: bytes, maximumLiveLeaseCount: 4)))
    }

    func testReplacementUsesExactRevisionAndRollbackOnOverlapRefusal() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let id = try XCTUnwrap(SceneRenderIdentifier(rawValue: 1))
        let neighbor = try XCTUnwrap(SceneRenderIdentifier(rawValue: 2))
        let red = try mesh([1, 0, 0])
        let blue = try mesh([0, 0, 1])
        let input = [SceneRenderMesh(identifier: id, mesh: red), .init(identifier: neighbor, mesh: red)]
        let budget = try XCTUnwrap(SceneSnapshotRendererBudget(maximumMeshes: 2, maximumInstances: 4,
                                                               maximumResourceBytes: 1 << 20))
        let probe = try SceneSnapshotRenderer(device: device, color: .bgra8Unorm_srgb, meshes: input, budget: budget)
        let bytes = probe.logicalResourceByteCount
        let limited = try ledger(bytes)
        let denied = try SceneSnapshotPreviewSession(device: device, color: .bgra8Unorm_srgb,
            meshes: input, budget: budget, sharedBudget: limited)
        let before = denied.revision
        XCTAssertThrowsError(try denied.replaceMesh(blue, identifier: id, expecting: before))
        XCTAssertEqual(denied.revision, before)
        XCTAssertEqual(denied.logicalRendererBytes, bytes)
        XCTAssertEqual(limited.snapshot.currentLogicalByteCount, bytes)
        try denied.close()
        XCTAssertEqual(limited.snapshot.liveLeaseCount, 0)

        let enough = try ledger(bytes * 2)
        let preview = try SceneSnapshotPreviewSession(device: device, color: .bgra8Unorm_srgb,
            meshes: input, budget: budget, sharedBudget: enough)
        let first = preview.revision
        XCTAssertThrowsError(try preview.replaceMesh(blue, identifier: id, expecting: before))
        XCTAssertEqual(try preview.replaceMesh(red, identifier: id, expecting: first), first)
        let next = try preview.replaceMesh(blue, identifier: id, expecting: first)
        XCTAssertEqual(next.generation, first.generation + 1)
        XCTAssertThrowsError(try preview.replaceMesh(red, identifier: neighbor, expecting: first))
        // The unrelated input remained exactly the previous mesh.
        XCTAssertEqual(try preview.replaceMesh(red, identifier: neighbor, expecting: next), next)
        XCTAssertEqual(enough.snapshot.liveLeaseCount, 1)
        XCTAssertEqual(enough.snapshot.currentLogicalByteCount, bytes)
        try preview.close()
        try preview.close()
        XCTAssertEqual(enough.snapshot.liveLeaseCount, 0)
        XCTAssertThrowsError(try preview.replaceMesh(red, identifier: id, expecting: next))
    }

    func testTwoPlacementsAndNeighborSubmitThroughNewRevision() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let source = """
        {"schemaVersion":1,"views":[{"identifier":1,"camera":{"positionMeters":[0,0,0],"orientationXYZW":[0,0,0,1]},
        "projection":{"verticalFieldOfViewRadians":1,"aspectRatio":1,"nearPlaneMeters":0.1,"farPlaneMeters":1000},
        "worldOriginMeters":[0,0,0],"maximumAxisOffsetMeters":100,"visibilityMask":1}],
        "instances":[{"identifier":1,"entityIdentifier":1,"meshIdentifier":1,"positionMeters":[-1,0,-6],
        "orientationXYZW":[0,0,0,1],"scale":[1,1,1],"visibilityMask":1},
        {"identifier":2,"entityIdentifier":2,"meshIdentifier":1,"positionMeters":[1,0,-6],
        "orientationXYZW":[0,0,0,1],"scale":[1,1,1],"visibilityMask":1},
        {"identifier":3,"entityIdentifier":3,"meshIdentifier":2,"positionMeters":[0,-2,-6],
        "orientationXYZW":[0,0,0,1],"scale":[1,1,1],"visibilityMask":1}]}
        """
        let document = try SceneDocument.decode(Data(source.utf8))
        let snapshot = try XCTUnwrap(document.makeSnapshot(frameIdentifier: 1, interpolationAlpha: 0))
        let id = try XCTUnwrap(SceneRenderIdentifier(rawValue: 1))
        let neighbor = try XCTUnwrap(SceneRenderIdentifier(rawValue: 2))
        let budget = try XCTUnwrap(SceneSnapshotRendererBudget(maximumMeshes: 2, maximumInstances: 4,
                                                               maximumResourceBytes: 1 << 20))
        let shared = try ledger(2 << 20)
        let preview = try SceneSnapshotPreviewSession(device: device, color: .bgra8Unorm_srgb,
            meshes: [.init(identifier: id, mesh: try mesh([1, 0, 0])),
                     .init(identifier: neighbor, mesh: try mesh([0, 1, 0]))],
            budget: budget, sharedBudget: shared)
        let targets = try SceneSnapshotRenderTargetSet(device: device, colorPixelFormat: .bgra8Unorm_srgb,
                                                       width: 64, height: 64)
        let first = preview.revision
        let frame = try preview.submit(snapshot: snapshot, viewIdentifier: id, pass: targets.makeRenderPassDescriptor(),
                                       expecting: first)
        try frame.waitUntilCompleted()
        XCTAssertEqual(frame.status, .completed)
        let second = try preview.replaceMesh(mesh([0, 0, 1]), identifier: id, expecting: first)
        XCTAssertThrowsError(try preview.submit(snapshot: snapshot, viewIdentifier: id,
                                                 pass: targets.makeRenderPassDescriptor(), expecting: first))
        let next = try preview.submit(snapshot: snapshot, viewIdentifier: id, pass: targets.makeRenderPassDescriptor(),
                                      expecting: second)
        try next.waitUntilCompleted()
        XCTAssertEqual(next.status, .completed)
        try preview.close()
        XCTAssertEqual(shared.snapshot.liveLeaseCount, 0)
    }


    func testBatchChangesPublishOneRevisionAndRejectInvalidGroupAtomically() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let a = try XCTUnwrap(SceneRenderIdentifier(rawValue: 1))
        let b = try XCTUnwrap(SceneRenderIdentifier(rawValue: 2))
        let unknown = try XCTUnwrap(SceneRenderIdentifier(rawValue: 3))
        let red = try mesh([1, 0, 0]), blue = try mesh([0, 0, 1]), green = try mesh([0, 1, 0])
        let shared = try ledger(2 << 20)
        let budget = try XCTUnwrap(SceneSnapshotRendererBudget(maximumMeshes: 2, maximumInstances: 4,
                                                               maximumResourceBytes: 1 << 20))
        let session = try SceneSnapshotPreviewSession(device: device, color: .bgra8Unorm_srgb,
            meshes: [.init(identifier: a, mesh: red), .init(identifier: b, mesh: red)],
            budget: budget, sharedBudget: shared)
        let before = session.revision
        let bytes = session.logicalRendererBytes
        XCTAssertThrowsError(try session.replaceMeshes([
            .init(identifier: a, mesh: blue), .init(identifier: a, mesh: green)
        ], expecting: before)) { error in
            XCTAssertEqual(error as? SceneSnapshotPreviewSession.Failure, .duplicateReplacement)
        }
        XCTAssertThrowsError(try session.replaceMeshes([
            .init(identifier: a, mesh: blue), .init(identifier: unknown, mesh: green)
        ], expecting: before)) { error in
            XCTAssertEqual(error as? SceneSnapshotPreviewSession.Failure, .unknownMesh)
        }
        XCTAssertEqual(session.revision, before)
        XCTAssertEqual(session.logicalRendererBytes, bytes)
        XCTAssertEqual(try session.replaceMeshes([.init(identifier: a, mesh: red),
            .init(identifier: b, mesh: red)], expecting: before), before)
        let next = try session.replaceMeshes([.init(identifier: b, mesh: green),
            .init(identifier: a, mesh: blue)], expecting: before)
        XCTAssertEqual(next.generation, before.generation + 1)
        XCTAssertEqual(try session.replaceMeshes([.init(identifier: a, mesh: blue),
            .init(identifier: b, mesh: green)], expecting: next), next)
        XCTAssertThrowsError(try session.replaceMeshes([.init(identifier: a, mesh: red)], expecting: before))
        XCTAssertEqual(shared.snapshot.liveLeaseCount, 1)
        try session.close()
        XCTAssertEqual(shared.snapshot.liveLeaseCount, 0)
    }
}
