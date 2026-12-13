import AegisPhysics
import XCTest

final class PhysicsCollisionSectorTests: XCTestCase {
    private typealias Sectors = PhysicsCollisionSectors<Int>
    private func mesh(_ height: Float) -> Sectors.Mesh {
        .init(position: [0, height, 0], vertices: [[-1, 0, -1], [-1, 0, 1], [1, 0, 1], [1, 0, -1]],
              indices: [0, 1, 2, 0, 2, 3])
    }

    func testCleanupCancellationAndRepeatedSlotReuse() throws {
        let world = try PhysicsWorld(maxBodies: 3, gravity: .zero)
        var sectors: Sectors? = try Sectors(world: world, maximumSectors: 1, maximumEstimatedBytes: 1024)
        let original = try XCTUnwrap(sectors).activate(mesh(0), using: XCTUnwrap(sectors).request(1))
        let old = try XCTUnwrap(sectors).request(1)
        let latest = try XCTUnwrap(sectors).request(1)
        XCTAssertThrowsError(try XCTUnwrap(sectors).cancel(old))
        try XCTUnwrap(sectors).cancel(latest)
        XCTAssertEqual(try world.raycast(from: [0, 4, 0], displacement: [0, -8, 0])?.body, original)
        XCTAssertThrowsError(try XCTUnwrap(sectors).activate(mesh(2), using: latest))
        for index in 2...10 {
            try XCTUnwrap(sectors).unload(index - 1)
            let abandoned = try XCTUnwrap(sectors).request(index)
            try XCTUnwrap(sectors).cancel(abandoned)
            let fresh = try XCTUnwrap(sectors).request(index)
            XCTAssertThrowsError(try XCTUnwrap(sectors).activate(mesh(0), using: abandoned))
            _ = try XCTUnwrap(sectors).activate(mesh(0), using: fresh)
        }
        sectors = nil
        XCTAssertNil(try world.raycast(from: [0, 4, 0], displacement: [0, -8, 0]))
    }

    func testSphereCrossesResidentSeamDuringReplacement() throws {
        let world = try PhysicsWorld(maxBodies: 4)
        let sectors = try Sectors(world: world, maximumSectors: 2, maximumEstimatedBytes: 1024)
        func tile(_ x: Float) -> Sectors.Mesh {
            .init(position: [x, 0, 0],
                  vertices: [[-1, 0, -1], [-1, 0, 1], [1, 0, 1], [1, 0, -1]],
                  indices: [0, 1, 2, 0, 2, 3], surface: .init(friction: 0))
        }
        _ = try sectors.activate(tile(-1), using: sectors.request(1))
        _ = try sectors.activate(tile(1), using: sectors.request(2))
        let ball = try world.createSphere(position: [-0.8, 0.3, 0], radius: 0.25,
                                          motion: .dynamic, surface: .init(friction: 0))
        try world.applyImpulse([2, 0, 0], to: ball)
        for tick in 0..<40 {
            if tick == 15 { _ = try sectors.activate(tile(1), using: sectors.request(2)) }
            try world.step(seconds: 1.0 / 60)
            let position = try world.transform(of: ball).position
            XCTAssertGreaterThan(position.y, 0.20)
        }
        XCTAssertGreaterThan(try world.transform(of: ball).position.x, 0.1)
    }

    func testReplacingAndRemovingSupportWakesSleepingBodies() throws {
        let world = try PhysicsWorld(maxBodies: 3)
        let sectors = try Sectors(world: world, maximumSectors: 1, maximumEstimatedBytes: 176)
        try sectors.activate(mesh(0), using: sectors.request(42))
        let ball = try world.createSphere(position: [0, 1, 0], radius: 0.25, motion: .dynamic)
        func settle() throws {
            for _ in 0..<180 { try world.step(seconds: 1 / 60) }
        }
        try settle()
        XCTAssertEqual(try world.transform(of: ball).position.y, 0.25, accuracy: 0.04)
        try sectors.activate(mesh(-1), using: sectors.request(42))
        try settle()
        XCTAssertEqual(try world.transform(of: ball).position.y, -0.75, accuracy: 0.04)
        try sectors.unload(42)
        for _ in 0..<30 { try world.step(seconds: 1 / 60) }
        XCTAssertLessThan(try world.transform(of: ball).position.y, -1.5)
    }

    func testBadCookKeepsResidentAndAllowsRetry() throws {
        let world = try PhysicsWorld(maxBodies: 2)
        let sectors = try Sectors(world: world, maximumSectors: 1, maximumEstimatedBytes: 176)
        let prior = try sectors.activate(mesh(0), using: sectors.request(1))
        let ticket = try sectors.request(1)
        let malformed = Sectors.Mesh(position: .zero, vertices: mesh(0).vertices, indices: [0, 1, 99])
        XCTAssertThrowsError(try sectors.activate(malformed, using: ticket))
        XCTAssertEqual(try world.raycast(from: [0, 2, 0], displacement: [0, -3, 0])?.body, prior)
        let new = try sectors.activate(mesh(1), using: ticket)
        XCTAssertNotEqual(prior, new)
    }

    func testReplacementStaleAndUnload() throws {
        let world = try PhysicsWorld(maxBodies: 3, gravity: .zero)
        let sectors = try Sectors(world: world, maximumSectors: 1, maximumEstimatedBytes: 1024)
        let stale = try sectors.request(7)
        let first = try sectors.request(7)
        XCTAssertThrowsError(try sectors.activate(mesh(0), using: stale))
        let old = try sectors.activate(mesh(0), using: first)
        let hit = try XCTUnwrap(world.raycast(from: [0, 4, 0], displacement: [0, -8, 0]))
        XCTAssertEqual(hit.body, old)
        XCTAssertEqual(hit.distance, 4, accuracy: 0.01)
        XCTAssertThrowsError(try sectors.request(8))
        let next = try sectors.request(7)
        let replacement = try sectors.activate(mesh(2), using: next)
        let updated = try XCTUnwrap(world.raycast(from: [0, 4, 0], displacement: [0, -8, 0]))
        XCTAssertEqual(updated.body, replacement)
        XCTAssertEqual(updated.distance, 2, accuracy: 0.01)
        try sectors.unload(7)
        XCTAssertNil(try world.raycast(from: [0, 4, 0], displacement: [0, -8, 0]))
        XCTAssertThrowsError(try sectors.activate(mesh(0), using: next))
        _ = try sectors.request(8)
    }

    func testFailedStageKeepsOldBodyAndUnloadCancelsTicket() throws {
        let world = try PhysicsWorld(maxBodies: 1, gravity: .zero)
        let sectors = try Sectors(world: world, maximumSectors: 1, maximumEstimatedBytes: 1024)
        let old = try sectors.activate(mesh(0), using: sectors.request(1))
        let ticket = try sectors.request(1)
        XCTAssertThrowsError(try sectors.activate(mesh(2), using: ticket)) {
            XCTAssertEqual($0 as? PhysicsError, .capacityReached)
        }
        XCTAssertEqual(try world.raycast(from: [0, 4, 0], displacement: [0, -8, 0])?.body, old)
        try sectors.unload(1)
        XCTAssertThrowsError(try sectors.activate(mesh(2), using: ticket))
    }

    func testByteLimitCountsOldAndStagedAndCancellation() throws {
        let world = try PhysicsWorld(maxBodies: 2)
        // Four SIMD3<Float> values use 64 bytes, six UInt32 indices use 24 bytes.
        let sectors = try Sectors(world: world, maximumSectors: 1, maximumEstimatedBytes: 175)
        _ = try sectors.activate(mesh(0), using: sectors.request(1))
        let ticket = try sectors.request(1)
        XCTAssertThrowsError(try sectors.activate(mesh(2), using: ticket)) {
            XCTAssertEqual($0 as? Sectors.Error, .capacityReached)
        }
        XCTAssertNotNil(try world.raycast(from: [0, 4, 0], displacement: [0, -8, 0]))
        try sectors.unload(1)
        XCTAssertThrowsError(try sectors.activate(mesh(2), using: ticket))
    }
}
