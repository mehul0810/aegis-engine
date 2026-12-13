import AegisPhysics
import XCTest

final class ProjectileTraceTests: XCTestCase {
    func testFastTraceHitsNearestSolidAndIgnoresSensor() throws {
        let world = try PhysicsWorld(maxBodies: 3, gravity: .zero)
        _ = try world.createBox(position: [1, 0, 0], halfExtent: [0.1, 1, 1], motion: .queryOnly)
        let wall = try world.createBox(position: [3, 0, 0], halfExtent: [0.05, 1, 1], motion: .stationary)
        _ = try world.createBox(position: [5, 0, 0], halfExtent: [0.05, 1, 1], motion: .stationary)
        var trace = try XCTUnwrap(ProjectileTrace(position: .zero, velocity: [200, 0, 0], acceleration: .zero, lifetime: 1))
        guard case let .impact(hit) = try trace.advance(in: world, seconds: 0.05) else { return XCTFail("Expected impact") }
        XCTAssertEqual(hit.body, wall)
        XCTAssertEqual(trace.position.x, 2.95, accuracy: 0.01)
        XCTAssertThrowsError(try trace.advance(in: world, seconds: 0.01))
    }

    func testGravityExpiryAndRejectedTickDoNotMutate() throws {
        let world = try PhysicsWorld(maxBodies: 1, gravity: .zero)
        var trace = try XCTUnwrap(ProjectileTrace(position: .zero, velocity: [10, 0, 0], acceleration: [0, -10, 0], lifetime: 0.075))
        XCTAssertThrowsError(try trace.advance(in: world, seconds: 0.1))
        XCTAssertEqual(trace.position, .zero)
        _ = try trace.advance(in: world, seconds: 0.05)
        guard case let .expired(position) = try trace.advance(in: world, seconds: 0.05) else { return XCTFail("Expected expiry") }
        XCTAssertEqual(position.x, 0.75, accuracy: 0.0001)
        XCTAssertEqual(position.y, -0.028125, accuracy: 0.0001)
        XCTAssertFalse(trace.isActive)
        XCTAssertNil(ProjectileTrace(position: [.nan, 0, 0], velocity: .zero, acceleration: .zero, lifetime: 1))
    }

    func testShooterExclusionStillHitsOtherDynamicBodies() throws {
        let world = try PhysicsWorld(maxBodies: 2, gravity: .zero)
        let shooter = try world.createSphere(position: .zero, radius: 0.5, motion: .dynamic)
        let target = try world.createSphere(position: [3, 0, 0], radius: 0.5, motion: .dynamic)
        var trace = try XCTUnwrap(ProjectileTrace(position: .zero, velocity: [100, 0, 0], acceleration: .zero, lifetime: 1))
        guard case let .impact(hit) = try trace.advance(in: world, seconds: 0.05, excluding: shooter)
        else { return XCTFail("Expected target impact") }
        XCTAssertEqual(hit.body, target)
        XCTAssertEqual(hit.position.x, 2.5, accuracy: 0.01)
        try world.remove(shooter)
        var retry = try XCTUnwrap(ProjectileTrace(position: .zero, velocity: [100, 0, 0], acceleration: .zero, lifetime: 1))
        XCTAssertThrowsError(try retry.advance(in: world, seconds: 0.05, excluding: shooter))
        XCTAssertEqual(retry.position, .zero)
        var stationary = try XCTUnwrap(ProjectileTrace(position: .zero, velocity: .zero, acceleration: .zero, lifetime: 1))
        XCTAssertThrowsError(try stationary.advance(in: world, seconds: 0.05, excluding: shooter))
        XCTAssertEqual(stationary.remainingSeconds, 1)
    }
}
