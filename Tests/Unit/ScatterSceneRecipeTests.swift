import AegisCore
import Foundation
import XCTest

final class ScatterSceneRecipeTests: XCTestCase {
    private func prefab() throws -> ScenePrefabV1 {
        let source = """
        {"schemaVersion":1,"views":[{"identifier":1,"camera":{"positionMeters":[0,0,0],"orientationXYZW":[0,0,0,1]},
        "projection":{"verticalFieldOfViewRadians":1,"aspectRatio":1,"nearPlaneMeters":0.1,"farPlaneMeters":1000},
        "worldOriginMeters":[0,0,0],"maximumAxisOffsetMeters":100,"visibilityMask":1}],
        "instances":[{"identifier":1,"entityIdentifier":1,"meshIdentifier":7,"positionMeters":[0,0,0],
        "orientationXYZW":[0,0,0,1],"scale":[1,1,1],"visibilityMask":1}]}
        """
        return try ScenePrefabV1(document: SceneDocument.decode(Data(source.utf8)), parents: [:], meshes: [7])
    }

    private func recipe(firstCopy: UInt32 = 10, size: SIMD2<Double> = [100, 50],
                        revision: UInt64 = 1) throws -> ScatterSceneRecipeV1 {
        try ScatterSceneRecipeV1(origin: XCTUnwrap(WorldPosition(meters: [1e12, 20, -1e12])),
                                extentMeters: size, firstCopy: firstCopy, seed: 42,
                                sourceRevision: revision, maximumHeightOffsetMeters: 100)
    }

    func testProgressiveDetailLeavesSurvivingPositionsAndIdentitiesUnchanged() throws {
        let recipe = try recipe()
        let prefab = try prefab()
        let scatter = ProgressiveScatter2D(seed: recipe.seed)
        let small = try recipe.build(prefab: prefab, candidateCount: 4, maximumInstances: 8) { _ in 2 }
        let large = try recipe.build(prefab: prefab, candidateCount: 8, maximumInstances: 8, previous: small) { _ in 2 }
        XCTAssertEqual(large.rebuiltCopies, 4)
        XCTAssertEqual(Array(large.instances.prefix(4)), small.instances)
        XCTAssertEqual(large.instances.count, 8)
        for i in 0..<8 {
            let offset = SIMD2<Double>(scatter.point(at: UInt32(i))) * recipe.extentMeters
            XCTAssertEqual(large.instances[i].currentPose.position.meters,
                           recipe.origin.meters + [offset.x, 2, offset.y])
            XCTAssertEqual(large.instances[i].identifier.rawValue, UInt64(10 + i) << 32 | 1)
        }
        let rebuilt = try recipe.build(prefab: prefab, candidateCount: 8, maximumInstances: 8) { _ in 2 }
        XCTAssertEqual(rebuilt.instances, large.instances)
        XCTAssertEqual(rebuilt.sha256, large.sha256)
        let smallAgain = try recipe.build(prefab: prefab, candidateCount: 4, maximumInstances: 8, previous: large) { _ in 2 }
        XCTAssertEqual(smallAgain.rebuiltCopies, 0)
        XCTAssertEqual(smallAgain.sha256, small.sha256)
    }

    func testExcludedSamplesAreNotRefilledAndTerrainChangesOnlyAffectedCopies() throws {
        let recipe = try recipe()
        let prefab = try prefab()
        let scatter = ProgressiveScatter2D(seed: recipe.seed)
        let omitted = SIMD2<Double>(scatter.point(at: 1)) * recipe.extentMeters
        let changed = SIMD2<Double>(scatter.point(at: 3)) * recipe.extentMeters
        let initial = try recipe.build(prefab: prefab, candidateCount: 5, maximumInstances: 5) {
            $0 == omitted ? nil : 0
        }
        XCTAssertEqual(initial.instances.map { $0.identifier.rawValue >> 32 }, [10, 12, 13, 14])
        let next = try recipe.build(prefab: prefab, candidateCount: 5, maximumInstances: 5, previous: initial) {
            $0 == omitted ? nil : ($0 == changed ? 3 : 0)
        }
        XCTAssertEqual(next.rebuiltCopies, 1)
        XCTAssertEqual(next.instances.map(\.identifier), initial.instances.map(\.identifier))
        XCTAssertEqual(next.instances[2].currentPose.position.meters.y, 23)
        XCTAssertNotEqual(next.sha256, initial.sha256)
        XCTAssertEqual(next.sha256, try recipe.build(prefab: prefab, candidateCount: 5, maximumInstances: 5) {
            $0 == omitted ? nil : ($0 == changed ? 3 : 0)
        }.sha256)
    }

    func testRejectOverflowAndInvalidSurfaceWithoutReplacingPreviousGeneration() throws {
        let recipe = try recipe()
        let prefab = try prefab()
        XCTAssertThrowsError(try self.recipe(firstCopy: 0))
        XCTAssertThrowsError(try self.recipe(revision: 0))
        XCTAssertThrowsError(try self.recipe(size: [.nan, 1]))
        XCTAssertThrowsError(try self.recipe(size: [1, 0]))
        let baseline = try recipe.build(prefab: prefab, candidateCount: 3, maximumInstances: 3) { _ in 2 }
        for height in [Double.nan, .infinity, 101, -101] {
            XCTAssertThrowsError(try recipe.build(prefab: prefab, candidateCount: 3, maximumInstances: 3,
                                                  previous: baseline) { _ in height })
        }
        var calls = 0
        for count in [-1, 257, Int.max] {
            XCTAssertThrowsError(try recipe.build(prefab: prefab, candidateCount: count, maximumInstances: 3) {
                _ in calls += 1; return 0
            })
        }
        XCTAssertThrowsError(try self.recipe(firstCopy: .max).build(prefab: prefab, candidateCount: 2,
                                                                     maximumInstances: 2) { _ in calls += 1; return 0 })
        XCTAssertEqual(calls, 0)
        XCTAssertThrowsError(try recipe.build(prefab: prefab, candidateCount: 3, maximumInstances: 2) { _ in 0 })
        XCTAssertThrowsError(try recipe.build(prefab: prefab, candidateCount: 3, maximumInstances: 3,
                                              previous: baseline, cancelled: { calls += 1; return calls == 3 }) { _ in 2 })
        XCTAssertEqual(try recipe.build(prefab: prefab, candidateCount: 3, maximumInstances: 3,
                                        previous: baseline) { _ in 2 }.rebuiltCopies, 0)
        XCTAssertTrue(try recipe.build(prefab: prefab, candidateCount: 3, maximumInstances: 0) { _ in nil }.instances.isEmpty)
    }
}
