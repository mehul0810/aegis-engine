import AegisPhysics
import XCTest

final class PhysicsRayTests: XCTestCase {
    func testNearestHitAndMotionFilter() throws {
        let world = try PhysicsWorld(maxBodies: 4, gravity: .zero)
        let stationary = try world.createBox(position: [2, 0, 0], halfExtent: [0.5, 1, 1], motion: .stationary)
        let dynamic = try world.createSphere(position: [5, 0, 0], radius: 0.5, motion: .dynamic)
        let sensor = try world.createSphere(position: [8, 0, 0], radius: 0.5, motion: .queryOnly)
        let near = try XCTUnwrap(world.raycast(from: .zero, displacement: [10, 0, 0]))
        XCTAssertEqual(near.body, stationary)
        XCTAssertEqual(near.distance, 1.5, accuracy: 0.02)
        XCTAssertEqual(near.position.x, 1.5, accuracy: 0.02)
        XCTAssertEqual(near.normal.x, -1, accuracy: 0.01)
        let middle = try XCTUnwrap(world.raycast(from: .zero, displacement: [10, 0, 0], filter: .dynamic))
        XCTAssertEqual(middle.body, dynamic)
        XCTAssertEqual(middle.distance, 4.5, accuracy: 0.02)
        XCTAssertEqual(try world.raycast(from: .zero, displacement: [10, 0, 0], filter: .queryOnly)?.body, sensor)
        XCTAssertNil(try world.raycast(from: .zero, displacement: [-10, 0, 0]))
        try world.remove(stationary)
        XCTAssertEqual(try world.raycast(from: .zero, displacement: [10, 0, 0])?.body, dynamic)
        let (copy, mapping) = try world.clone()
        XCTAssertEqual(try copy.raycast(from: .zero, displacement: [10, 0, 0])?.body, mapping[dynamic])
    }

    func testInsideAndInvalidInputs() throws {
        let world = try PhysicsWorld(maxBodies: 1)
        _ = try world.createSphere(position: .zero, radius: 1, motion: .stationary)
        let hit = try XCTUnwrap(world.raycast(from: .zero, displacement: [2, 0, 0]))
        XCTAssertEqual(hit.distance, 0)
        XCTAssertEqual(hit.normal.x, -1, accuracy: 0.001)
        XCTAssertThrowsError(try world.raycast(from: .zero, displacement: .zero))
        XCTAssertThrowsError(try world.raycast(from: [.nan, 0, 0], displacement: [1, 0, 0]))
        XCTAssertThrowsError(try world.raycast(from: .zero, displacement: [1001, 0, 0]))
        XCTAssertThrowsError(try world.raycast(from: .zero, displacement: [1, 0, 0], filter: []))
        XCTAssertThrowsError(try world.raycast(from: .zero, displacement: [1, 0, 0], filter: .init(rawValue: 16)))
    }
}

extension PhysicsRayTests {
    func testFullWorldRayBatchAndSlotReuse() throws {
        let world = try PhysicsWorld(maxBodies: 256)
        func floor() throws -> PhysicsBody {
            try world.createBox(position: [0, -0.5, 0], halfExtent: [5, 0.5, 5], motion: .stationary)
        }
        let old = try floor()
        for i in 1...255 {
            _ = try world.createSphere(position: [Float(i), 10, 0], radius: 0.2, motion: .dynamic)
        }
        let start = DispatchTime.now().uptimeNanoseconds
        var count = 0
        for i in 0..<4096 {
            let hit = try world.raycast(from: [Float(i % 4), 1, 0], displacement: [0, -2, 0], filter: .stationary)
            if hit?.body == old { count += 1 }
        }
        let elapsed = DispatchTime.now().uptimeNanoseconds - start
        XCTAssertEqual(count, 4096)
        print("4096 stationary rays in 256-body world, ns per ray = \(elapsed / 4096)")
        try world.remove(old)
        let replacement = try floor()
        XCTAssertNotEqual(old, replacement)
        XCTAssertEqual(try world.raycast(from: [0, 1, 0], displacement: [0, -2, 0])?.body, replacement)
    }
}
