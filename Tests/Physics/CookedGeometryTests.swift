import AegisPhysics
import XCTest

final class CookedGeometryTests: XCTestCase {
    private let floor: [SIMD3<Float>] = [[-5, 0, -5], [-5, 0, 5], [5, 0, 5], [5, 0, -5]]
    private let triangles: [UInt32] = [0, 1, 2, 0, 2, 3]
    private let pyramid: [SIMD3<Float>] = [
        [-0.3, 0, -0.3], [-0.3, 0, 0.3], [0.3, 0, 0.3], [0.3, 0, -0.3], [0, 0.6, 0]
    ]

    func testFastHullOnCookedFloorAndCloneSurvivesOriginalRemoval() throws {
        let world = try PhysicsWorld(maxBodies: 2)
        let ground = try world.createStaticMesh(position: .zero, vertices: floor, indices: triangles)
        let body = try world.createConvexHull(position: [1, 2, 0], points: pyramid)
        let hit = try XCTUnwrap(world.raycast(from: [1, 3, 0], displacement: [0, -4, 0], filter: .stationary))
        XCTAssertEqual(hit.body, ground)
        XCTAssertEqual(hit.normal.y, 1, accuracy: 0.001)
        XCTAssertEqual(hit.distance, 3, accuracy: 0.001)
        try world.applyImpulse([0, -100, 0], to: body)
        let (clone, map) = try world.clone()
        let other = try XCTUnwrap(map[body])
        try world.step(seconds: 0.05)
        try clone.step(seconds: 0.05)
        XCTAssertEqual(try world.transform(of: body), try clone.transform(of: other))
        XCTAssertGreaterThan(try world.transform(of: body).position.y, -0.06)
        try world.remove(ground)
        try world.remove(body)
        for _ in 0..<120 { try clone.step(seconds: 1 / 60) }
        XCTAssertEqual(try clone.transform(of: other).position.y, 0, accuracy: 0.05)
    }

    func testObliquePlanarHullRefusalPreservesSlotForVolume() throws {
        let world = try PhysicsWorld(maxBodies: 1)
        let flat: [SIMD3<Float>] = [.zero, [1, 1, 0], [1, 0, 1], [2, 1, 1]]
        for points in [flat, Array(flat.reversed()), Array(repeating: .zero, count: 128)] {
            XCTAssertThrowsError(try world.createConvexHull(position: .zero, points: points)) {
                XCTAssertEqual($0 as? PhysicsError, .invalidInput)
            }
        }
        let body = try world.createConvexHull(position: .zero, points: flat + [[0, 0, 1]])
        try world.step(seconds: 1 / 60)
        XCTAssertLessThan(try world.transform(of: body).position.y, 0)
    }

    func testRejectedGeometryConsumesNoBodySlot() throws {
        let world = try PhysicsWorld(maxBodies: 1)
        for indices: [UInt32] in [[], [1, 2], [0, 1, .max], [0, 1, 1], [0, 1, 2, 0, 1, 2]] {
            XCTAssertThrowsError(try world.createStaticMesh(position: .zero, vertices: floor, indices: indices)) {
                XCTAssertEqual($0 as? PhysicsError, .invalidInput)
            }
        }
        for points in [floor, Array(pyramid.prefix(3)), pyramid + [[.nan, 0, 0]],
                       Array(repeating: SIMD3<Float>.zero, count: 129)] {
            XCTAssertThrowsError(try world.createConvexHull(position: .zero, points: points)) {
                XCTAssertEqual($0 as? PhysicsError, .invalidInput)
            }
        }
        _ = try world.createConvexHull(position: .zero, points: pyramid)
        XCTAssertThrowsError(try world.createStaticMesh(position: .zero, vertices: floor, indices: triangles)) {
            XCTAssertEqual($0 as? PhysicsError, .capacityReached)
        }
    }
    func testMalformedTopologyDoesNotReportFullWorldInsteadOfInvalidInput() throws {
        let world = try PhysicsWorld(maxBodies: 1)
        let ground = try world.createStaticMesh(position: .zero, vertices: floor, indices: triangles)
        for bad: [UInt32] in [[0, 1, .max], [0, 1, 1], [0, 1, 2, 0, 2, 9]] {
            XCTAssertThrowsError(try world.createStaticMesh(position: .zero, vertices: floor, indices: bad)) {
                XCTAssertEqual($0 as? PhysicsError, .invalidInput)
            }
        }
        XCTAssertEqual(try world.raycast(from: [0, 1, 0], displacement: [0, -2, 0],
            filter: .stationary)?.body, ground)
        try world.remove(ground)
        let collinear: [SIMD3<Float>] = [[0, 0, 0], [1, 1, 1], [2, 2, 2]]
        XCTAssertThrowsError(try world.createStaticMesh(position: .zero, vertices: collinear, indices: [0, 1, 2])) {
            XCTAssertEqual($0 as? PhysicsError, .invalidInput)
        }
        _ = try world.createStaticMesh(position: .zero, vertices: floor, indices: triangles)
    }
}
