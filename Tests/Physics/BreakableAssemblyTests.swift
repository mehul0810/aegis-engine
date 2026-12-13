import AegisPhysics
import XCTest

final class BreakableAssemblyTests: XCTestCase {
    private var parts: [BreakableAssembly.Fragment] {
        [.init(offset: [-0.26, 0, 0], halfExtent: [0.24, 0.5, 0.5], mass: 1),
         .init(offset: [0.26, 0, 0], halfExtent: [0.24, 0.5, 0.5], mass: 1)]
    }

    func testImpactFracturesOnceAndExpires() throws {
        let world = try PhysicsWorld(maxBodies: 3, gravity: .zero)
        let prop = try BreakableAssembly(world: world, position: .zero, halfExtent: [0.5, 0.5, 0.5],
                                         fragments: parts, fractureImpulse: 5, fragmentLifetime: 0.1)
        XCTAssertFalse(try prop.impact(impulse: [4, 0, 0]))
        XCTAssertEqual(prop.status, .intact)
        XCTAssertTrue(try prop.impact(impulse: [6, 0, 0]))
        XCTAssertFalse(try prop.impact(impulse: [6, 0, 0]))
        XCTAssertEqual(prop.status, .broken)
        let near = try XCTUnwrap(world.raycast(from: [-3, 0, 0], displacement: [6, 0, 0], filter: .dynamic))
        XCTAssertLessThan(near.distance, 3)
        for _ in 0..<3 {
            try prop.advance(seconds: 0.05)
            try world.step(seconds: 0.05)
        }
        XCTAssertEqual(prop.status, .unloaded)
        XCTAssertNil(try world.raycast(from: [-3, 0, 0], displacement: [6, 0, 0]))
        XCTAssertThrowsError(try prop.impact(impulse: [6, 0, 0]))
    }

    func testCapacityFailureRollsBackAndPreservesSource() throws {
        let world = try PhysicsWorld(maxBodies: 2, gravity: .zero)
        let prop = try BreakableAssembly(world: world, position: .zero, halfExtent: [0.5, 0.5, 0.5],
                                         fragments: parts, fractureImpulse: 5, fragmentLifetime: 1)
        XCTAssertThrowsError(try prop.impact(impulse: [6, 0, 0]))
        XCTAssertEqual(prop.status, .intact)
        XCTAssertNotNil(try world.raycast(from: [-3, 0, 0], displacement: [6, 0, 0], filter: .stationary))
        XCTAssertNil(try world.raycast(from: [-3, 0, 0], displacement: [6, 0, 0], filter: .dynamic))
        try prop.unload()
        _ = try world.createSphere(position: .zero, radius: 0.2, motion: .dynamic)
    }

    func testCompliantBoxBoundedRecoveryAndCleanup() throws {
        let world = try PhysicsWorld(maxBodies: 1, gravity: .zero)
        var prop: CompliantProp? = try CompliantProp(world: world, position: .zero, halfExtent: [0.5, 0.5, 0.5],
                                                     maximumDisplacement: 0.2, angularFrequency: 8)
        try prop?.displace(50)
        XCTAssertEqual(try XCTUnwrap(prop).displacement, 0.2, accuracy: 0.001)
        var previous: Float = 0.21
        for _ in 0..<120 {
            try prop?.advance(seconds: 1 / 60)
            try world.step(seconds: 1 / 60)
            let displacement = try XCTUnwrap(prop).displacement
            XCTAssertLessThanOrEqual(displacement, previous)
            XCTAssertGreaterThanOrEqual(displacement, 0)
            previous = displacement
        }
        XCTAssertLessThan(try XCTUnwrap(prop).displacement, 0.001)
        XCTAssertThrowsError(try prop?.displace(.nan))
        prop = nil
        XCTAssertNil(try world.raycast(from: [-3, 0, 0], displacement: [6, 0, 0]))
    }
}
