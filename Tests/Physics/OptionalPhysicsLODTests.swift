import AegisPhysics
import XCTest

final class OptionalPhysicsLODTests: XCTestCase {
    typealias LOD = OptionalPhysicsLOD<Int>

    func testDistancePriorityAndBoundedChanges() throws {
        let world = try PhysicsWorld(maxBodies: 4, gravity: .zero)
        let mandatory = try world.createBox(position: [0, -2, 0], halfExtent: [2, 0.5, 2], motion: .stationary)
        let lod = try LOD(world: world, maximumEntries: 3)
        try lod.register(1, position: [1, 0, 0], halfExtent: [0.1, 0.1, 0.1])
        try lod.register(2, position: [3, 0, 0], halfExtent: [0.1, 0.1, 0.1])
        try lod.register(3, position: [9, 0, 0], halfExtent: [0.1, 0.1, 0.1], priority: 1)
        let first = try lod.update(observer: .zero, grant: .init(maxActive: 2, maxChanges: 1))
        XCTAssertEqual(first.promoted, 1)
        XCTAssertNotNil(try lod.activeBody(for: 3))
        let second = try lod.update(observer: .zero, grant: .init(maxActive: 2, maxChanges: 1))
        XCTAssertEqual(second.promoted, 1)
        XCTAssertNotNil(try lod.activeBody(for: 1))
        let reduced = try lod.update(observer: .zero, grant: .init(maxActive: 0, maxChanges: 1))
        XCTAssertEqual(reduced.demoted, 1)
        XCTAssertEqual(reduced.active, 1)
        XCTAssertEqual(try world.transform(of: mandatory).position.y, -2, accuracy: 0.001)
        let done = try lod.update(observer: .zero, grant: .init(maxActive: 0, maxChanges: 1))
        XCTAssertEqual(done.active, 0)
    }

    func testRestoreOnReentryAndReacquireBody() throws {
        let world = try PhysicsWorld(maxBodies: 2, gravity: .zero)
        let lod = try LOD(world: world, maximumEntries: 1)
        try lod.register(1, position: .zero, halfExtent: [0.5, 0.5, 0.5], mass: 2)
        _ = try lod.update(observer: .zero, grant: .init(maxActive: 1, maxChanges: 1))
        let old = try XCTUnwrap(lod.activeBody(for: 1))
        try world.applyImpulse([2, 0, 0], to: old)
        try world.step(seconds: 0.05)
        let saved = try world.transform(of: old)
        _ = try lod.update(observer: .zero, grant: .init(maxActive: 0, maxChanges: 1))
        XCTAssertThrowsError(try world.transform(of: old))
        _ = try lod.update(observer: .zero, grant: .init(maxActive: 1, maxChanges: 1))
        let restored = try XCTUnwrap(lod.activeBody(for: 1))
        XCTAssertNotEqual(old, restored)
        XCTAssertEqual(try world.transform(of: restored).position.x, saved.position.x, accuracy: 0.001)
        XCTAssertEqual(try world.velocity(at: saved.position, of: restored).x, 1, accuracy: 0.01)
        try lod.unregister(1)
        XCTAssertThrowsError(try lod.activeBody(for: 1))
    }

    func testReentryAfterCapacityDenialPreservesAccumulatedMomentum() throws {
        let world = try PhysicsWorld(maxBodies: 2, gravity: .zero)
        let size = SIMD3<Float>(repeating: 0.5)
        let mandatory = try world.createBox(position: [-5, 0, 0], halfExtent: size, motion: .stationary)
        let lod = try LOD(world: world, maximumEntries: 1)
        try lod.register(1, position: .zero, halfExtent: size, mass: 1000)
        let grant = LOD.Grant(maxActive: 1, maxChanges: 1)
        _ = try lod.update(observer: .zero, grant: grant)
        let old = try XCTUnwrap(lod.activeBody(for: 1))
        XCTAssertThrowsError(try world.applyImpulse([120_000, 0, 0], to: old))
        for _ in 0..<2 { try world.applyImpulse([60_000, 0, 0], to: old) }
        try world.step(seconds: 0.01)
        let saved = try world.bodyMotion(of: old)
        XCTAssertGreaterThan(saved.linearVelocity.x, 100)
        _ = try lod.update(observer: .zero, grant: .init(maxActive: 0, maxChanges: 1))
        let blocker = try world.createBox(position: [5, 0, 0], halfExtent: size, motion: .stationary)
        XCTAssertTrue(try lod.update(observer: .zero, grant: grant).admissionFailed)
        XCTAssertNil(try lod.activeBody(for: 1))
        try world.remove(blocker)
        XCTAssertFalse(try lod.update(observer: .zero, grant: grant).admissionFailed)
        let restored = try XCTUnwrap(lod.activeBody(for: 1))
        XCTAssertNotEqual(restored, old)
        XCTAssertEqual(try world.bodyMotion(of: restored), saved)
        _ = try lod.update(observer: .zero, grant: grant)
        XCTAssertEqual(try world.bodyMotion(of: restored), saved)
        XCTAssertEqual(try world.transform(of: mandatory).position, [-5, 0, 0])
    }

    func testAdmissionFailureDoesNotDisturbMandatoryBody() throws {
        let world = try PhysicsWorld(maxBodies: 1, gravity: .zero)
        let mandatory = try world.createBox(position: .zero, halfExtent: [1, 1, 1], motion: .stationary)
        let lod = try LOD(world: world, maximumEntries: 1)
        try lod.register(5, position: [5, 0, 0], halfExtent: [0.5, 0.5, 0.5])
        let result = try lod.update(observer: .zero, grant: .init(maxActive: 1, maxChanges: 1))
        XCTAssertTrue(result.admissionFailed)
        XCTAssertEqual(result.active, 0)
        XCTAssertNil(try lod.activeBody(for: 5))
        XCTAssertEqual(try world.transform(of: mandatory).position, .zero)
        try world.remove(mandatory)
        XCTAssertEqual(try lod.update(observer: .zero, grant: .init(maxActive: 1, maxChanges: 1)).active, 1)
    }
}
