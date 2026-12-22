import AegisCore
import Foundation
import XCTest

final class ScenePrefabTests: XCTestCase {
    private let source = """
    {"schemaVersion":1,"views":[{"identifier":1,"camera":{"positionMeters":[0,0,0],"orientationXYZW":[0,0,0,1]},
    "projection":{"verticalFieldOfViewRadians":1,"aspectRatio":1,"nearPlaneMeters":0.1,"farPlaneMeters":1000},
    "worldOriginMeters":[0,0,0],"maximumAxisOffsetMeters":100,"visibilityMask":1}],
    "instances":[{"identifier":2,"entityIdentifier":22,"meshIdentifier":8,"positionMeters":[1,0,0],
    "orientationXYZW":[0,0,0,1],"scale":[1,1,1],"visibilityMask":1},
    {"identifier":1,"entityIdentifier":11,"meshIdentifier":7,"positionMeters":[0,0,-4],
    "orientationXYZW":[0,0,0,1],"scale":[2,2,2],"visibilityMask":1}]}
    """

    private func pose(_ point: SIMD3<Double>, _ rotation: SIMD4<Float> = [0,0,0,1],
                      scale: SIMD3<Float> = [1,1,1]) throws -> SceneRenderPose {
        try XCTUnwrap(SceneRenderPose(position: XCTUnwrap(WorldPosition(meters: point)),
                                       orientation: XCTUnwrap(SceneRenderOrientation(xyzw: rotation)), scale: scale))
    }

    func testPinnedHierarchyAndOverrides() throws {
        let doc = try SceneDocument.decode(Data(source.utf8))
        for invalid: [UInt64: UInt64] in [[2:1,1:2], [1:1], [1:3], [3:1]] {
            XCTAssertThrowsError(try ScenePrefabV1(document: doc, parents: invalid, meshes: [7,8]))
        }
        XCTAssertThrowsError(try ScenePrefabV1(document: doc, parents: [2:1], meshes: [7]))
        let prefab = try ScenePrefabV1(document: doc, parents: [2:1], meshes: [7,8,9])
        let root = try pose([1e12,0,1e12], [0,1,0,0])
        let first = try prefab.instantiate(copy: 1, root: root)
        XCTAssertEqual(first.map(\.identifier.rawValue), [0x100000001,0x100000002])
        XCTAssertEqual(first.map(\.entityIdentifier.rawValue), [0x10000000b,0x100000016])
        let child = try XCTUnwrap(first.last?.currentPose)
        XCTAssertEqual(child.position.meters.x, 1e12 - 2, accuracy: 0.001)
        XCTAssertEqual(child.position.meters.z, 1e12 + 4, accuracy: 0.001)
        XCTAssertEqual(child.scale, [2,2,2])
        let second = try prefab.instantiate(copy: 2, root: root, meshOverrides: [2:9],
                                            poseOverrides: [1: try pose([0,1,0])])
        XCTAssertEqual(second.last?.meshIdentifier.rawValue, 9)
        XCTAssertEqual(second.last?.currentPose.position.meters, [1e12 - 1,1,1e12])
        XCTAssertNotEqual(first.last?.identifier, second.last?.identifier)
        XCTAssertThrowsError(try prefab.instantiate(copy: 0, root: root))
        XCTAssertThrowsError(try prefab.instantiate(copy: 1, root: root, meshOverrides: [2:99]))
        XCTAssertThrowsError(try prefab.instantiate(copy: 1, root: root, poseOverrides: [3:root]))
        XCTAssertThrowsError(try prefab.instantiate(copy: 1, root: pose(.zero, scale: [2,1,1])))
        XCTAssertEqual(try prefab.instantiate(copy: 1, root: root), first)
    }

    func testSeededOverridesComposeRebuildAndRecover() throws {
        typealias Placement = SeededSceneV1.Placement
        let doc = try SceneDocument.decode(Data(source.utf8))
        let prefab = try ScenePrefabV1(document: doc, parents: [2:1], meshes: [7,8,9])
        let placements = try (1...64).map { i in
            Placement(copy: UInt32(i), root: try pose([1e12 + Double(i) * 4,0,1e12]), jitterCentimeters: 100)
        }
        func build(_ items: [Placement], previous: SeededSceneV1? = nil,
                   cancelled: () -> Bool = { false }) throws -> SeededSceneV1 {
            try SeededSceneV1(prefab: prefab, sourceRevision: 1, seed: 42, placements: items,
                              maximumInstances: 128, previous: previous, cancelled: cancelled)
        }
        let baseline = try build(placements)
        let root = placements[1].root
        func edit(_ meshes: [UInt64: UInt64], _ poses: [UInt64: SceneRenderPose]) throws -> [Placement] {
            var items = placements
            items[1] = try Placement(copy: 2, root: root, jitterCentimeters: 100,
                                     meshOverrides: meshes, poseOverrides: poses)
            return items
        }
        let parent = try pose([0,3,-4], [0,1,0,0], scale: [2,2,2])
        let meshOnly = try build(edit([2:9], [:]), previous: baseline)
        XCTAssertEqual(meshOnly.rebuiltCopies, 1)
        XCTAssertEqual(meshOnly.instances[3].meshIdentifier.rawValue, 9)
        XCTAssertEqual(meshOnly.instances[3].currentPose, baseline.instances[3].currentPose)
        XCTAssertNotEqual(meshOnly.sha256, baseline.sha256)

        let both = try edit([2:9], [1:parent])
        let updated = try build(both, previous: meshOnly)
        XCTAssertEqual(updated.rebuiltCopies, 1)
        XCTAssertEqual(updated.instances.prefix(2), baseline.instances.prefix(2))
        XCTAssertEqual(updated.instances.dropFirst(4), baseline.instances.dropFirst(4))
        let child = updated.instances[3]
        XCTAssertEqual(child.identifier, baseline.instances[3].identifier)
        XCTAssertEqual(child.entityIdentifier, baseline.instances[3].entityIdentifier)
        XCTAssertEqual(child.currentPose.position.meters.x, baseline.instances[3].currentPose.position.meters.x - 4, accuracy: 0.001)
        XCTAssertEqual(child.currentPose.position.meters.y, 3, accuracy: 0.001)
        XCTAssertEqual(child.currentPose.position.meters.z, baseline.instances[3].currentPose.position.meters.z, accuracy: 0.001)
        XCTAssertNotEqual(updated.sha256, meshOnly.sha256)
        let replay = try build(both.reversed())
        XCTAssertEqual(updated.sha256, replay.sha256)
        XCTAssertEqual(updated.instances, replay.instances)
        XCTAssertEqual(try build(both.reversed(), previous: updated).rebuiltCopies, 0)
        XCTAssertLessThanOrEqual(updated.logicalInstanceBytes, 128 << 10)

        let excessive = Dictionary(uniqueKeysWithValues: (1...65).map { (UInt64($0), UInt64(7)) })
        XCTAssertThrowsError(try edit(excessive, [:]))
        XCTAssertThrowsError(try edit([:], excessive.mapValues { _ in parent }))
        XCTAssertThrowsError(try build(edit([2:99], [:]), previous: updated))
        XCTAssertThrowsError(try build(edit([:], [3:parent]), previous: updated))
        XCTAssertThrowsError(try build(edit([:], [1:pose(.zero, scale: [1,2,1])]), previous: updated))
        var polls = 0
        XCTAssertThrowsError(try build(placements, previous: updated) { polls += 1; return polls == 3 }) {
            XCTAssertTrue($0 is CancellationError)
        }
        let restored = try build(placements, previous: updated)
        XCTAssertEqual(restored.rebuiltCopies, 1)
        XCTAssertEqual(restored.instances, baseline.instances)
        XCTAssertEqual(restored.sha256, baseline.sha256)
        var samples = [UInt64]()
        for _ in 0..<20 {
            let start = DispatchTime.now().uptimeNanoseconds
            let fresh = try build(both)
            samples.append(DispatchTime.now().uptimeNanoseconds - start)
            XCTAssertEqual(fresh.sha256, updated.sha256)
        }
        let p95 = samples.sorted()[18]
        let digest = updated.sha256.map { String(format: "%02x", $0) }.joined()
        // Independent little-endian encoding with a half-turn on copy 2.
        XCTAssertEqual(digest, "544800f7597c37a3b432cfead03337a89979561d37505df16afb72c3971f9cd9")
        print("Edited scene p95 ns=\(p95) logicalBytes=\(updated.logicalInstanceBytes) sha256=\(digest)")
        if ProcessInfo.processInfo.environment["AEGIS_MEASURE_SCENES"] == "1" { XCTAssertLessThan(p95, 33_340_000) }
    }

    func testSeededPlacementRebuildAndRollback() throws {
        let doc = try SceneDocument.decode(Data(source.utf8))
        let prefab = try ScenePrefabV1(document: doc, parents: [2:1], meshes: [7,8,9])
        typealias Placement = SeededSceneV1.Placement
        let placements = try (1...64).map { i in
            Placement(copy: UInt32(i), root: try pose([1e12 + Double(i) * 4,0,1e12]), jitterCentimeters: 100)
        }
        func build(_ items: [Placement], previous: SeededSceneV1? = nil, seed: UInt64 = 42,
                   revision: UInt64 = 1, maximum: Int = 128, cancelled: () -> Bool = { false }) throws -> SeededSceneV1 {
            try SeededSceneV1(prefab: prefab, sourceRevision: revision, seed: seed, placements: items,
                              maximumInstances: maximum, previous: previous, cancelled: cancelled)
        }
        let initial = try build([Placement(copy: 1, root: pose([0,0,0]), jitterCentimeters: 0)])
        let signed = [Placement(copy: 1, root: try pose([-0.0,0,0]), jitterCentimeters: 0)]
        XCTAssertEqual(try build(signed, previous: initial).sha256, try build(signed).sha256)
        let baseline = try build(placements)
        XCTAssertEqual(baseline.instances.count, 128)
        XCTAssertLessThanOrEqual(baseline.logicalInstanceBytes, 128 << 10)
        XCTAssertEqual(baseline.rebuiltCopies, 64)
        let replay = try build(placements.reversed())
        XCTAssertEqual(replay.instances, baseline.instances)
        XCTAssertEqual(replay.sha256, baseline.sha256)
        let reseeded = try build(placements, previous: baseline, seed: 43)
        XCTAssertNotEqual(reseeded.instances, baseline.instances)
        XCTAssertEqual(reseeded.rebuiltCopies, 64)
        XCTAssertEqual(try build(placements, previous: baseline, revision: 2).rebuiltCopies, 64)
        XCTAssertThrowsError(try build(placements, maximum: 127))
        XCTAssertThrowsError(try build(placements, revision: 0))
        XCTAssertThrowsError(try build([placements[0],placements[0]]))
        var changed = placements
        changed[1] = Placement(copy: 2, root: try pose([1e12,10,1e12]), jitterCentimeters: 100)
        var polls = 0
        XCTAssertThrowsError(try build(changed, previous: baseline) { polls += 1; return polls == 4 }) {
            XCTAssertTrue($0 is CancellationError)
        }
        let updated = try build(changed, previous: baseline)
        XCTAssertEqual(updated.rebuiltCopies, 1)
        XCTAssertEqual(updated.instances.dropFirst(4), baseline.instances.dropFirst(4))
        XCTAssertNotEqual(updated.sha256, baseline.sha256)
        XCTAssertEqual(updated.sha256, try build(changed).sha256)
        XCTAssertEqual(try build(placements, previous: baseline).rebuiltCopies, 0)
        let empty = try build([], previous: updated, maximum: 0)
        XCTAssertTrue(empty.instances.isEmpty)
        XCTAssertEqual(empty.logicalInstanceBytes, 0)
        XCTAssertEqual(try build(placements, previous: empty).sha256, baseline.sha256)
        var samples = [UInt64]()
        for _ in 0..<20 {
            let start = DispatchTime.now().uptimeNanoseconds
            let fresh = try build(placements)
            samples.append(DispatchTime.now().uptimeNanoseconds - start)
            XCTAssertEqual(fresh.sha256, baseline.sha256)
        }
        let p95 = samples.sorted()[18]
        let digest = baseline.sha256.map { String(format: "%02x", $0) }.joined()
        // Independently encoded little-endian records, with integer-centimetre offsets.
        XCTAssertEqual(digest, "aa495bf20fcf88bc48997f42133ac0b483ff87490514396794956d0d6fb1dca2")
        print("Scene generation p95 ns=\(p95) logicalBytes=\(baseline.logicalInstanceBytes) sha256=\(digest)")
        if ProcessInfo.processInfo.environment["AEGIS_MEASURE_SCENES"] == "1" { XCTAssertLessThan(p95, 33_340_000) }
    }
}
