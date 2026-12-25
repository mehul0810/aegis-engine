import AegisCore
import Foundation
import XCTest

final class ScenePrefabHierarchyTests: XCTestCase {
    typealias Hierarchy = ScenePrefabHierarchyV1

    private func local(_ point: SIMD3<Double>, rotation: SIMD4<Float> = [0,0,0,1],
                       scale: SIMD3<Float> = [1,1,1]) throws -> SceneRenderPose {
        try XCTUnwrap(SceneRenderPose(position: XCTUnwrap(WorldPosition(meters: point)),
                                      orientation: XCTUnwrap(SceneRenderOrientation(xyzw: rotation)), scale: scale))
    }

    private func template(id: UInt64, revision: UInt64 = 1, mesh: UInt64, offset: Int) throws -> Hierarchy.Template {
        let source = """
        {"schemaVersion":1,"views":[{"identifier":1,"camera":{"positionMeters":[0,0,0],"orientationXYZW":[0,0,0,1]},
        "projection":{"verticalFieldOfViewRadians":1,"aspectRatio":1,"nearPlaneMeters":0.1,"farPlaneMeters":1000},
        "worldOriginMeters":[0,0,0],"maximumAxisOffsetMeters":100,"visibilityMask":1}],
        "instances":[{"identifier":5,"entityIdentifier":6,"meshIdentifier":\(mesh),"positionMeters":[\(offset),0,0],
        "orientationXYZW":[0,0,0,1],"scale":[1,1,1],"visibilityMask":1}]}
        """
        let prefab = try ScenePrefabV1(document: SceneDocument.decode(Data(source.utf8)),
                                       parents: [:], meshes: [mesh, 99])
        return .init(id: id, revision: revision, prefab: prefab)
    }

    private func sceneTemplates() throws -> [Hierarchy.Template] {
        try [template(id: 1, mesh: 7, offset: 1), template(id: 2, mesh: 8, offset: 2)]
    }

    private func placements(root: Double = 1e12) throws -> [Hierarchy.Placement] {
        try [
            .init(copy: 1, templateID: 2, root: local([1,0,0]),
                attachment: .init(parentCopy: 3, parentNode: 5)),
            .init(copy: 2, templateID: 2, root: local([root,5,0])),
            .init(copy: 3, templateID: 1, root: local([root,0,0], rotation: [0,1,0,0], scale: [2,2,2]))
        ]
    }

    private func build(_ placements: [Hierarchy.Placement], templates: [Hierarchy.Template]? = nil,
                       prior: Hierarchy? = nil, max: Int = 3, depth: Int = 4,
                       version: Int = 1, cancelled: () -> Bool = { false }) throws -> Hierarchy {
        try Hierarchy(schemaVersion: version, sourceRevision: 1, templates: templates ?? sceneTemplates(),
                      placements: placements, maximumInstances: max, maximumDepth: depth,
                      previous: prior, cancelled: cancelled)
    }

    func testDifferentTemplatesComposeAtLargeOriginAndRebuildDeterministically() throws {
        let rows = try placements()
        let first = try build(rows)
        XCTAssertEqual(first.instances.count, 3)
        XCTAssertEqual(first.rebuiltCopies, 3)
        let child = try XCTUnwrap(first.instances.first { $0.identifier.rawValue == 0x100000005 })
        XCTAssertEqual(child.meshIdentifier.rawValue, 8)
        XCTAssertEqual(child.entityIdentifier.rawValue, 0x100000006)
        // Parent root turns 180 degrees and doubles all three x offsets:
        // parent node 1 m, attachment 1 m, child node 2 m.
        XCTAssertEqual(child.currentPose.position.meters.x, 1e12 - 8, accuracy: 0.001)
        XCTAssertEqual(child.currentPose.scale, [2,2,2])
        let again = try build(Array(rows.reversed()), templates: Array(sceneTemplates().reversed()), prior: first)
        XCTAssertEqual(again.rebuiltCopies, 0)
        XCTAssertEqual(again.instances, first.instances)
        XCTAssertEqual(again.sha256, first.sha256)

        var changed = rows
        changed[2] = try .init(copy: 3, templateID: 1, root: rows[2].root,
                               meshOverrides: [5:99], poseOverrides: [5: local([3,0,0])])
        // Rebuild parent and dependent child but not independent root.
        let edited = try build(changed, prior: again)
        XCTAssertEqual(edited.rebuiltCopies, 2)
        XCTAssertNotEqual(edited.sha256, first.sha256)
        XCTAssertEqual(edited.instances.first { $0.identifier == child.identifier }?.currentPose.position.meters.x,
                       1e12 - 12)
        XCTAssertEqual(edited.instances.first { $0.identifier.rawValue == 0x300000005 }?.meshIdentifier.rawValue, 99)
        XCTAssertEqual(edited.instances.first { $0.identifier == child.identifier }?.meshIdentifier.rawValue, 8)
    }

    func testRemovalFailureAndRecoveryRetainPriorGeneration() throws {
        let rows = try placements()
        let prior = try build(rows)
        XCTAssertThrowsError(try build([rows[0], rows[1]], prior: prior)) {
            XCTAssertEqual($0 as? Hierarchy.Failure, .unknownParent(copy: 1))
        }
        let removed = try build([rows[1]], prior: prior)
        XCTAssertEqual(removed.instances.count, 1)
        XCTAssertEqual(removed.removedCopies, [1,3])
        XCTAssertEqual(removed.rebuiltCopies, 0)
        let restored = try build(rows, prior: removed)
        XCTAssertEqual(restored.sha256, prior.sha256)
        XCTAssertEqual(restored.rebuiltCopies, 2)
        XCTAssertEqual(prior.instances.count, 3)
        XCTAssertThrowsError(try build(rows, prior: prior, cancelled: { true }))
        XCTAssertEqual(try build(rows, prior: prior).rebuiltCopies, 0)
    }

    func testRejectCyclesUnknownAnchorWrongVersionAndBudgets() throws {
        let rows = try placements()
        let a = try Hierarchy.Placement(copy: 1, templateID: 1, root: local(.zero),
                                        attachment: .init(parentCopy: 3, parentNode: 5))
        let b = try Hierarchy.Placement(copy: 3, templateID: 2, root: local(.zero),
                                        attachment: .init(parentCopy: 1, parentNode: 5))
        XCTAssertThrowsError(try build([a,b])) { XCTAssertEqual($0 as? Hierarchy.Failure, .cycle) }
        let unknown = try Hierarchy.Placement(copy: 1, templateID: 2, root: local(.zero),
                                              attachment: .init(parentCopy: 3, parentNode: 6))
        XCTAssertThrowsError(try build([unknown,rows[2]])) {
            XCTAssertEqual($0 as? Hierarchy.Failure, .unknownAnchor(copy: 1))
        }
        XCTAssertThrowsError(try build(rows, max: 2))
        XCTAssertThrowsError(try build(rows, depth: 1))
        XCTAssertThrowsError(try build(rows, version: 2))
        XCTAssertThrowsError(try build([rows[0],rows[0],rows[2]]))
        let bad = try Hierarchy.Placement(copy: 1, templateID: 1, root: local(.zero), meshOverrides: [5:100])
        XCTAssertThrowsError(try build([bad])) {
            XCTAssertEqual($0 as? Hierarchy.Failure, .invalidOverride(copy: 1, reason: .invalidReference))
        }
    }

    func testDestinationViewBudget() throws {
        let built = try build(placements())
        let origin = try XCTUnwrap(WorldPosition(meters: [1e12,0,0]))
        let camera = SceneCameraPose(position: origin, orientation: .identity)
        let projection = try XCTUnwrap(ScenePerspectiveProjection(verticalFieldOfViewRadians: 1, aspectRatio: 1,
                                                                   nearPlaneMeters: 0.1, farPlaneMeters: 100))
        func view(_ maximum: Double) throws -> SceneRenderView {
            try XCTUnwrap(SceneRenderView(identifier: XCTUnwrap(SceneRenderIdentifier(rawValue: 1)),
                previousCameraPose: camera, currentCameraPose: camera, projection: projection,
                worldOrigin: origin, maximumAxisOffsetMeters: maximum))
        }
        let budget = try XCTUnwrap(SceneRenderSnapshotBudget(maximumViews: 1, maximumInstances: 3,
                                                            maximumLogicalBytes: 65_536))
        XCTAssertNotNil(try built.makeSnapshot(frameIdentifier: 1, views: [view(20)], budget: budget))
        XCTAssertNil(try built.makeSnapshot(frameIdentifier: 1, views: [view(1)], budget: budget))
    }
}
