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
