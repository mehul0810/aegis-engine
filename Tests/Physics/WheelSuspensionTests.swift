import simd
import AegisPhysics
import XCTest

final class WheelSuspensionTests: XCTestCase {
    private func contact(length: Float = 0.3, velocity: Float = 0,
                         forward: SIMD3<Float> = [1, 0, 0],
                         normal: SIMD3<Float> = [0, 1, 0],
                         longitudinal: Float = 0, lateral: Float = 0) -> WheelSuspension.Contact {
        .init(length: length, compressionVelocity: velocity, normal: normal, forward: forward,
              longitudinalForce: longitudinal, lateralForce: lateral)
    }

    func testSpringDamperAndContactLoss() throws {
        let wheel = try XCTUnwrap(WheelSuspension(restLength: 0.5, springRate: 20_000,
                                                  damping: 1_000, maximumLoad: 6_000, friction: 1))
        XCTAssertEqual(try XCTUnwrap(wheel.force(contact: nil)).world, .zero)
        XCTAssertEqual(try XCTUnwrap(wheel.force(contact: contact(velocity: 1))).normalLoad, 5_000, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(wheel.force(contact: contact(velocity: -10))).normalLoad, 0)
        XCTAssertEqual(try XCTUnwrap(wheel.force(contact: contact(length: 0, velocity: 10))).normalLoad, 6_000)
        XCTAssertEqual(try XCTUnwrap(wheel.force(contact: contact(length: 0.5))).normalLoad, 0)
    }

    func testCombinedTractionRespectsFrictionCircle() throws {
        let wheel = try XCTUnwrap(WheelSuspension(restLength: 0.5, springRate: 20_000,
                                                  damping: 0, maximumLoad: 10_000, friction: 0.5))
        let result = try XCTUnwrap(wheel.force(contact: contact(longitudinal: 3_000, lateral: 4_000)))
        XCTAssertEqual(result.normalLoad, 4_000, accuracy: 0.01)
        XCTAssertEqual(result.world.x, 1_200, accuracy: 0.01)
        XCTAssertEqual(result.world.y, 4_000, accuracy: 0.01)
        XCTAssertEqual(result.world.z, -1_600, accuracy: 0.01)
    }

    func testInvalidAndUnreachableContactsAreRejected() throws {
        XCTAssertNil(WheelSuspension(restLength: .nan, springRate: 1, damping: 1, maximumLoad: 1, friction: 1))
        XCTAssertNil(WheelSuspension(restLength: 1, springRate: -1, damping: 1, maximumLoad: 1, friction: 1))
        let wheel = try XCTUnwrap(WheelSuspension(restLength: 0.5, springRate: 1,
                                                  damping: 1, maximumLoad: 1, friction: 1))
        XCTAssertNil(wheel.force(contact: contact(length: 0.6)))
        XCTAssertNil(wheel.force(contact: contact(velocity: .infinity)))
        XCTAssertNil(wheel.force(contact: contact(normal: [0, 2, 0])))
        XCTAssertNil(wheel.force(contact: contact(forward: [0, 1, 0])))
        XCTAssertNil(wheel.force(contact: contact(longitudinal: .nan)))
    }
    func testRayContactAppliesSuspensionAtOffset() throws {
        let world = try PhysicsWorld(maxBodies: 2, gravity: .zero)
        let road = try world.createBox(position: [0, -0.5, 0], halfExtent: [10, 0.5, 10], motion: .stationary)
        let chassis = try world.createBox(position: [0, 1, 0], halfExtent: [1, 0.2, 1], motion: .dynamic, mass: 1_000)
        let hit = try XCTUnwrap(world.raycast(from: [0.75, 0.5, 0], displacement: [0, -1, 0], filter: .stationary))
        XCTAssertEqual(hit.body, road)
        XCTAssertEqual(hit.distance, 0.5, accuracy: 0.001)
        let suspension = try XCTUnwrap(WheelSuspension(restLength: 0.8, springRate: 20_000,
                                                       damping: 1_000, maximumLoad: 10_000, friction: 1))
        let before = try world.velocity(at: hit.position, of: chassis)
        let force = try XCTUnwrap(suspension.force(contact: .init(
            length: hit.distance, compressionVelocity: -before.y,
            normal: hit.normal, forward: [1, 0, 0], longitudinalForce: 0, lateralForce: 0)))
        try world.applyImpulse(force.world * (1.0 / 60.0), at: hit.position, to: chassis)
        let right = try world.velocity(at: [0.75, 1, 0], of: chassis)
        let left = try world.velocity(at: [-0.75, 1, 0], of: chassis)
        XCTAssertGreaterThan(right.y, left.y)
        XCTAssertGreaterThan(right.y, 0)
        XCTAssertThrowsError(try world.applyImpulse([0, 1, 0], at: hit.position, to: road))
        XCTAssertThrowsError(try world.applyImpulse([.nan, 0, 0], at: hit.position, to: chassis))
        XCTAssertThrowsError(try world.applyImpulse([0, 100_000, 0], at: [100_000, 0, 0], to: chassis))
        XCTAssertEqual(try world.velocity(at: [0.75, 1, 0], of: chassis), right)
    }

}

extension WheelSuspensionTests {
    func testFourWheelRideHeightAndDrive() throws {
        let world = try PhysicsWorld(maxBodies: 2)
        let road = try world.createBox(position: [0, -0.5, 0], halfExtent: [50, 0.5, 50], motion: .stationary)
        let chassis = try world.createBox(position: [0, 1.1, 0], halfExtent: [1, 0.2, 1.5],
                                          motion: .dynamic, mass: 1_000)
        let wheel = try XCTUnwrap(WheelSuspension(restLength: 0.5, springRate: 25_000,
                                                  damping: 4_000, maximumLoad: 9_000, friction: 0.9))
        let mounts: [SIMD3<Float>] = [[-0.8, 0, -1], [0.8, 0, -1], [-0.8, 0, 1], [0.8, 0, 1]]
        let dt: Float = 1 / 60
        for tick in 0..<300 {
            let pose = try world.transform(of: chassis)
            let rotation = simd_quatf(vector: pose.rotation)
            let samples = try mounts.compactMap { offset in
                try wheel.sample(in: world, chassis: chassis, mount: pose.position + rotation.act(offset),
                                 down: rotation.act([0, -1, 0]), forward: rotation.act([0, 0, 1]),
                                 radius: 0.3, longitudinalForce: tick >= 180 ? 500 : 0, lateralResistance: 800)
            }
            if tick == 0 { XCTAssertTrue(samples.isEmpty) }
            if tick >= 180 {
                XCTAssertEqual(samples.count, 4)
                XCTAssertEqual(pose.position.y, 0.8 - 9_810 / 100_000, accuracy: 0.02)
            }
            for sample in samples {
                XCTAssertEqual(sample.ground, road)
                try world.applyImpulse(sample.force.world * dt, at: sample.point, to: chassis)
            }
            try world.step(seconds: dt)
        }
        let position = try world.transform(of: chassis).position
        XCTAssertGreaterThan(position.z, 3)
        XCTAssertEqual(position.x, 0, accuracy: 0.02)
    }
}

extension WheelSuspensionTests {
    func testRotatingChassisDampsAgainstInclinedRoad() throws {
        let world = try PhysicsWorld(maxBodies: 2, gravity: .zero)
        let road = try world.createStaticMesh(position: .zero,
            vertices: [[-5, -2.5, -5], [-5, -2.5, 5], [5, 2.5, 5], [5, 2.5, -5]],
            indices: [0, 1, 2, 0, 2, 3])
        let center: SIMD3<Float> = [0, 0.6, 1]
        let chassis = try world.createBox(position: center, halfExtent: [0.2, 0.1, 0.2],
                                          motion: .dynamic, mass: 100)
        let wheel = try XCTUnwrap(WheelSuspension(restLength: 0.5, springRate: 10_000,
                                                  damping: 1_000, maximumLoad: 9_000, friction: 1))
        func sample(_ body: PhysicsBody) throws -> WheelSuspension.Sample? {
            try wheel.sample(in: world, chassis: body, mount: center, down: [0, -1, 0],
                             forward: [0, 0, 1], radius: 0.2, longitudinalForce: 0, lateralResistance: 0)
        }
        XCTAssertThrowsError(try sample(road)) {
            XCTAssertEqual($0 as? PhysicsError, .requiresDynamicBody)
        }
        let baseline = try XCTUnwrap(sample(chassis))
        try world.applyImpulse([0, 1, 0], at: center + [0.2, 0, 0], to: chassis)
        try world.applyImpulse([0, -1, 0], at: center - [0.2, 0, 0], to: chassis)
        let rotating = try XCTUnwrap(sample(chassis))
        // Pure roll leaves the mount still. The road rises by 0.5 m per metre along x.
        let speed = try world.velocity(at: rotating.point, of: chassis).x
        XCTAssertGreaterThan(speed, 0)
        XCTAssertEqual(rotating.force.normalLoad - baseline.force.normalLoad, 500 * speed, accuracy: 0.1)
    }
}
