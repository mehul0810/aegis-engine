import AegisPhysics
import XCTest

final class VehicleControllerTests: XCTestCase {
    private func fixture() throws -> (PhysicsWorld, PhysicsBody, VehicleController) {
        let world = try PhysicsWorld(maxBodies: 2)
        _ = try world.createBox(position: [0, -0.5, 0], halfExtent: [100, 0.5, 100], motion: .stationary)
        let chassis = try world.createBox(position: [0, 0.8, 0], halfExtent: [0.8, 0.2, 1.2],
                                          motion: .dynamic, mass: 1_000)
        let suspension = try XCTUnwrap(WheelSuspension(restLength: 0.5, springRate: 25_000,
                                                      damping: 4_000, maximumLoad: 9_000, friction: 1))
        let mounts: [SIMD3<Float>] = [[-0.7, 0, -0.9], [0.7, 0, -0.9], [-0.7, 0, 0.9], [0.7, 0, 0.9]]
        let wheels = try mounts.enumerated().map { index, position in
            let drive = try XCTUnwrap(WheelDrivetrain(radius: 0.35, inertia: 2, driveTorque: 400,
                                                      brakeTorque: 1_200, slipStiffness: 1_000,
                                                      maximumSteerRadians: 0.4))
            return try XCTUnwrap(VehicleController.Wheel(mount: position, suspension: suspension,
                                                        drivetrain: drive, steers: index >= 2, driven: true))
        }
        return (world, chassis, try XCTUnwrap(VehicleController(wheels: wheels)))
    }

    private func run(friction: Float, steering: Float, brake: Bool) throws -> SIMD3<Float> {
        let (world, chassis, initial) = try fixture()
        var vehicle = initial
        for tick in 0..<360 {
            let braking = brake && tick >= 180
            let input = WheelDrivetrain.Input(throttle: braking ? 0 : 1, brake: braking ? 1 : 0, steering: steering)
            _ = try vehicle.apply(in: world, chassis: chassis, seconds: 1.0 / 60,
                                  input: input, friction: friction, lateralResistance: 2_000)
            try world.step(seconds: 1.0 / 60)
        }
        return try world.transform(of: chassis).position
    }

    func testSplitGripChangesAccelerationAndMirrorsYaw() throws {
        func launch(left: Float, right: Float) throws -> (speed: Float, yaw: Float) {
            let (world, chassis, initial) = try fixture()
            var vehicle = initial
            // The first tick spins up the wheels. The second transfers torque to the road.
            for _ in 0..<2 {
                let count = try vehicle.apply(in: world, chassis: chassis, seconds: 1.0 / 60,
                    input: .init(throttle: 1), frictionAtContact: { $0.position.x < 0 ? left : right },
                    lateralResistance: 2_000)
                XCTAssertEqual(count, 4)
                try world.step(seconds: 1.0 / 60)
            }
            let center = try world.transform(of: chassis).position
            let a = try world.velocity(at: center - SIMD3<Float>(1, 0, 0), of: chassis)
            let b = try world.velocity(at: center + SIMD3<Float>(1, 0, 0), of: chassis)
            return ((a.z + b.z) / 2, (a.z - b.z) / 2)
        }
        let dry = try launch(left: 1, right: 1)
        let wet = try launch(left: 0.05, right: 0.05)
        let leftDry = try launch(left: 1, right: 0.05)
        let rightDry = try launch(left: 0.05, right: 1)
        XCTAssertGreaterThan(dry.speed, leftDry.speed)
        XCTAssertGreaterThan(leftDry.speed, wet.speed)
        XCTAssertEqual(leftDry.speed, rightDry.speed, accuracy: 0.0001)
        XCTAssertEqual(dry.yaw, 0, accuracy: 0.0001)
        XCTAssertGreaterThan(leftDry.yaw, 0.001)
        XCTAssertEqual(leftDry.yaw, -rightDry.yaw, accuracy: 0.0001)
    }

    func testBadLastSurfaceSampleAbortsWholeTickAndAllowsRetry() throws {
        let (world, chassis, initial) = try fixture()
        var vehicle = initial
        let center = try world.transform(of: chassis).position
        for invalid in [Float.nan, .infinity, -0.01, 4.01] {
            var samples = 0
            XCTAssertThrowsError(try vehicle.apply(in: world, chassis: chassis, seconds: 1.0 / 60,
                input: .init(throttle: 1), frictionAtContact: { _ in
                    samples += 1
                    return samples == 4 ? invalid : 1
                }, lateralResistance: 2_000)) {
                XCTAssertEqual($0 as? PhysicsError, .invalidInput)
            }
            XCTAssertEqual(samples, 4)
            XCTAssertTrue(vehicle.wheels.allSatisfy { $0.drivetrain.angularVelocity == 0 })
            XCTAssertEqual(try world.velocity(at: center, of: chassis), .zero)
        }
        XCTAssertEqual(try vehicle.apply(in: world, chassis: chassis, seconds: 1.0 / 60,
            input: .init(throttle: 1), frictionAtContact: { _ in 1 }, lateralResistance: 2_000), 4)
        XCTAssertTrue(vehicle.wheels.allSatisfy { $0.drivetrain.angularVelocity > 0 })
        XCTAssertGreaterThan(try world.velocity(at: center, of: chassis).y, 0)
    }

    func testDryWetSteeringAndBrakingReplay() throws {
        let dry = try run(friction: 1, steering: 0, brake: false)
        let wet = try run(friction: 0.05, steering: 0, brake: false)
        let stopped = try run(friction: 1, steering: 0, brake: true)
        let steered = try run(friction: 1, steering: 0.5, brake: false)
        XCTAssertGreaterThan(dry.z, 1)
        XCTAssertGreaterThan(dry.z, wet.z)
        XCTAssertLessThan(stopped.z, dry.z)
        XCTAssertGreaterThan(abs(steered.x), 0.1)
        XCTAssertEqual(try run(friction: 1, steering: 0, brake: false).z, dry.z, accuracy: 0.02)
    }

    func testExitSkipsBlockedSideUsingLiveCapsuleQueries() throws {
        let world = try PhysicsWorld(maxBodies: 1)
        _ = try world.createBox(position: [2, 1, 0], halfExtent: [0.5, 1, 0.5], motion: .stationary)
        var seat = VehicleSeat()
        XCTAssertTrue(seat.enter())
        let exit = try seat.exit(candidates: [[2, 0, 0], [-2, 0, 0]], maximumDistance: 2) {
            try world.isCapsuleClear(feet: $0, radius: 0.3, cylinderHalfHeight: 0.5)
        }
        XCTAssertEqual(exit, [-2, 0, 0])
        XCTAssertEqual(seat.state, .empty)
    }

    func testExitUsesWorldCapsuleClearance() throws {
        let world = try PhysicsWorld(maxBodies: 1)
        _ = try world.createBox(position: [2, 1, 0], halfExtent: [0.5, 1, 0.5], motion: .stationary)
        var seat = VehicleSeat()
        XCTAssertTrue(seat.enter())
        XCTAssertFalse(try seat.exit(clearance: world.isCapsuleClear(feet: [2, 0, 0], radius: 0.3,
                                                                      cylinderHalfHeight: 0.5)))
        XCTAssertEqual(seat.state, .occupied)
        XCTAssertTrue(try seat.exit(clearance: world.isCapsuleClear(feet: [5, 0, 0], radius: 0.3,
                                                                    cylinderHalfHeight: 0.5)))
    }
}
