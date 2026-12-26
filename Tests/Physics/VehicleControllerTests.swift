@testable import AegisPhysics
import XCTest
import simd

final class VehicleControllerTests: XCTestCase {
    func testFastSpinningBodyCanBeCapturedAndRestored() throws {
        for impulse: SIMD3<Float> in [[0, 20, 0], [0, 20, 20]] {
            let world = try PhysicsWorld(maxBodies: 1, gravity: .zero)
            let body = try world.createBox(position: .zero, halfExtent: [0.5, 0.5, 0.5], motion: .dynamic, mass: 1)
            try world.applyImpulse(impulse, at: [0.5, 0, 0], to: body)
            let spin = try world.velocity(at: [1, 0, 0], of: body) - world.velocity(at: .zero, of: body)
            XCTAssertGreaterThan(simd_length(spin), 47)
            let captured = try world.bodyMotion(of: body)
            let (_, _, vehicle) = try fixture()
            let bytes = vehicle.checkpoint(motion: captured, vehicleID: 1, configurationID: 1, tick: 0)
            let decoded = try vehicle.restoring(bytes, vehicleID: 1, configurationID: 1, tick: 0)
            XCTAssertEqual(decoded.motion, captured)
            let restoredWorld = try PhysicsWorld(maxBodies: 1, gravity: .zero)
            let restored = try restoredWorld.createDynamicBox(restoring: decoded.motion, halfExtent: [0.5, 0.5, 0.5], mass: 1)
            XCTAssertEqual(try restoredWorld.bodyMotion(of: restored), captured)
            try world.step(seconds: 1.0 / 1000)
            try restoredWorld.step(seconds: 1.0 / 1000)
            XCTAssertEqual(try restoredWorld.bodyMotion(of: restored), try world.bodyMotion(of: body))
        }
    }

    func testMotionRecordRoundingBandPreservesVelocityAndRejectsOutside() throws {
        let (world, body, vehicle) = try fixture()
        let initial = try vehicle.checkpoint(motion: world.bodyMotion(of: body), vehicleID: 1, configurationID: 1, tick: 0)
        // Use the pinned Jolt JPH_PI bit pattern for this boundary check.
        let joltAngularMaximum = Float(bitPattern: 0x40490fdb) * 0.25 * 60
        for (offset, maximum): (Int, Float) in [(316, 500), (328, joltAngularMaximum)] {
            var edge = maximum
            for _ in 0..<4 { edge = edge.nextUp }
            func record(_ value: Float) -> Data {
                var data = initial
                withUnsafeBytes(of: value.bitPattern.bigEndian) { data.replaceSubrange(offset..<(offset + 4), with: $0) }
                return data
            }
            let saved = try vehicle.restoring(record(edge), vehicleID: 1, configurationID: 1, tick: 0)
            let fresh = try PhysicsWorld(maxBodies: 1, gravity: .zero)
            let restored = try fresh.createDynamicBox(restoring: saved.motion, halfExtent: [0.5, 0.5, 0.5], mass: 1)
            XCTAssertEqual(try fresh.bodyMotion(of: restored), saved.motion)
            XCTAssertThrowsError(try vehicle.restoring(record(edge.nextUp), vehicleID: 1, configurationID: 1, tick: 0), "offset \(offset)")
            try fresh.step(seconds: 1.0 / 1000)
            _ = try fresh.bodyMotion(of: restored)
        }
    }

    func testFastMultiAxisLinearMotionCanBeCapturedAndRestored() throws {
        let world = try PhysicsWorld(maxBodies: 1, gravity: .zero)
        let body = try world.createBox(position: .zero, halfExtent: [0.5, 0.5, 0.5], motion: .dynamic, mass: 1)
        try world.applyImpulse([300, 400, 0], to: body)
        let saved = try world.bodyMotion(of: body)
        XCTAssertEqual(simd_length(saved.linearVelocity), 500, accuracy: 0.001)
        let fresh = try PhysicsWorld(maxBodies: 1, gravity: .zero)
        let restored = try fresh.createDynamicBox(restoring: saved, halfExtent: [0.5, 0.5, 0.5], mass: 1)
        XCTAssertEqual(try fresh.bodyMotion(of: restored), saved)
        try fresh.step(seconds: 1.0 / 1000)
        _ = try fresh.bodyMotion(of: restored)
    }

    func testSpinningBodyCaptureAcrossDirections() throws {
        for i in 1...32 {
            let world = try PhysicsWorld(maxBodies: 1, gravity: .zero)
            let body = try world.createBox(position: .zero, halfExtent: [0.5, 0.5, 0.5], motion: .dynamic, mass: 1)
            let impulse: SIMD3<Float> = [Float(i * 3 - 50) * 0.2, Float(i * 7 - 80) * 0.2,
                                        Float(i * 11 - 100) * 0.2]
            try world.applyImpulse(impulse, at: [0.4, 0.3, 0.2], to: body)
            let saved = try world.bodyMotion(of: body)
            let fresh = try PhysicsWorld(maxBodies: 1, gravity: .zero)
            let restored = try fresh.createDynamicBox(restoring: saved, halfExtent: [0.5, 0.5, 0.5], mass: 1)
            XCTAssertEqual(try fresh.bodyMotion(of: restored), saved, "impulse \(i)")
        }
    }
    private func fixture(capacity: Int = 2, scheduling: PhysicsScheduling = .serial) throws -> (PhysicsWorld, PhysicsBody, VehicleController) {
        let world = try PhysicsWorld(maxBodies: capacity, scheduling: scheduling)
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

    func testVehicleStepRefusesBeforeImpulseAndRetriesExactlyOnce() throws {
        let (world, body, car) = try fixture()
        let (control, reference, expected) = try fixture()
        let grant = PhysicsWorld.rigidStepScratchBoundBytes
        var cars = [VehicleController.Entry(id: 1, chassis: body, controller: car, input: .init(throttle: 1))]
        let before = try world.bodyMotion(of: body)
        func tick(_ limit: Int, _ bytes: Int) throws -> (contacts: Int, workers: Int) {
            try VehicleController.step(&cars, in: world, seconds: 1.0 / 60, sharedWorkerLimit: limit,
                                       scratchBudgetBytes: bytes, frictionAtContact: { _, _ in 1 }, lateralResistance: 2_000)
        }
        for (limit, bytes, error) in [(0, grant - 1, PhysicsError.capacityReached), (-1, grant, .invalidInput)] {
            XCTAssertThrowsError(try tick(limit, bytes)) { XCTAssertEqual($0 as? PhysicsError, error) }
            XCTAssertEqual(try world.bodyMotion(of: body), before)
            XCTAssertEqual(cars[0].controller.wheels.map(\.localPose), car.wheels.map(\.localPose))
            XCTAssertTrue(cars[0].controller.wheels.allSatisfy { $0.contact == nil && $0.drivetrain.angularVelocity == 0 })
        }
        var baseline = expected
        let hits = try baseline.apply(in: control, chassis: reference, seconds: 1.0 / 60, input: .init(throttle: 1),
                                      friction: 1, lateralResistance: 2_000)
        try control.step(seconds: 1.0 / 60)
        let result = try tick(0, grant)
        XCTAssertEqual(result.workers, 0)
        XCTAssertEqual(result.contacts, hits)
        XCTAssertEqual(hits, 4)
        XCTAssertEqual(try world.bodyMotion(of: body), try control.bodyMotion(of: reference))
        XCTAssertEqual(cars[0].controller.wheels.map(\.localPose), baseline.wheels.map(\.localPose))
    }

    func testVehicleBatchRejectsLastContactAndPreservesCallerOrderOnRetry() throws {
        let (world, first, template) = try fixture(capacity: 3)
        let second = try world.createBox(position: [4, 0.8, 0], halfExtent: [0.8, 0.2, 1.2],
                                         motion: .dynamic, mass: 1_000)
        func entry(_ id: UInt64, _ body: PhysicsBody) -> VehicleController.Entry {
            .init(id: id, chassis: body, controller: template, input: .init(throttle: 1))
        }
        let one = entry(1, first), two = entry(2, second)
        var calls = [UInt64]()
        func apply(_ cars: inout [VehicleController.Entry], reject: Bool = false) throws -> Int {
            try VehicleController.apply(&cars, in: world, seconds: 1.0 / 60, frictionAtContact: { id, _ in
                calls.append(id)
                return reject && calls.count == 8 ? .nan : 1
            }, lateralResistance: 2_000)
        }
        for var bad in [[], [one, entry(1, second)], [one, entry(2, first)],
                        Array(repeating: one, count: VehicleController.maximumBatchCount + 1)] {
            XCTAssertThrowsError(try apply(&bad))
        }
        XCTAssertTrue(calls.isEmpty)
        var cars = [two, one]
        let before = try cars.map { try world.bodyMotion(of: $0.chassis) }
        XCTAssertThrowsError(try apply(&cars, reject: true))
        XCTAssertEqual(calls, [1, 1, 1, 1, 2, 2, 2, 2])
        XCTAssertEqual(try cars.map { try world.bodyMotion(of: $0.chassis) }, before)
        for car in cars { XCTAssertEqual(car.controller.wheels.map(\.localPose), template.wheels.map(\.localPose)) }
        XCTAssertEqual(try apply(&cars), 8)
        XCTAssertEqual(cars.map(\.id), [2, 1])
        for car in cars {
            XCTAssertGreaterThan(try world.bodyMotion(of: car.chassis).linearVelocity.y, 0)
            XCTAssertTrue(car.controller.wheels.allSatisfy { $0.drivetrain.angularVelocity > 0 })
        }
    }

    func testFullVehicleBatchReleasesAndRecoversSharedWorkerWithoutLosingTicks() throws {
        let count = VehicleController.maximumBatchCount
        let grant = PhysicsWorld.rigidStepScratchBoundBytes
        let policy = PhysicsScheduling.adaptive(maxWorkers: 1, minimumActiveBodies: 2)
        func fleet(_ scheduling: PhysicsScheduling) throws -> (PhysicsWorld, [VehicleController.Entry]) {
            let (world, first, template) = try fixture(capacity: count + 1, scheduling: scheduling)
            let cars = try (0..<count).map { index in
                let center = SIMD3<Float>(Float(index % 8) * 4, 0.8, Float(index / 8) * 5)
                let body = index == 0 ? first : try world.createBox(position: center, halfExtent: [0.8, 0.2, 1.2],
                                                                   motion: .dynamic, mass: 1_000)
                return VehicleController.Entry(id: UInt64(index), chassis: body, controller: template,
                                               input: .init(throttle: 0.25))
            }
            return (world, cars)
        }
        var (world, cars) = try fleet(policy)
        guard world.reservedWorkers == 1 else {
            throw XCTSkip("No initial worker reservation available for the vehicle pressure test")
        }
        var (serial, reference) = try fleet(.serial)
        for tick in 1...180 {
            guard policy.currentLimit == 1 else { throw XCTSkip("Host power or CPU policy prevents helper recovery") }
            let limit = (61...120).contains(tick) ? 0 : 1
            if tick == 120 || tick == 180 {
                let reserved = world.reservedWorkers
                XCTAssertThrowsError(try VehicleController.step(&cars, in: world, seconds: 1 / 60,
                    sharedWorkerLimit: limit, scratchBudgetBytes: grant - 1,
                    frictionAtContact: { _, _ in 1 }, lateralResistance: 2_000)) {
                    XCTAssertEqual($0 as? PhysicsError, .capacityReached)
                }
                XCTAssertEqual(world.reservedWorkers, reserved)
            }
            let result = try VehicleController.step(&cars, in: world, seconds: 1 / 60,
                sharedWorkerLimit: limit, scratchBudgetBytes: grant,
                frictionAtContact: { _, _ in 1 }, lateralResistance: 2_000)
            XCTAssertEqual(result.contacts, count * 4)
            XCTAssertEqual(result.workers, tick <= 60 || tick == 180 ? 1 : 0, "tick \(tick)")
            XCTAssertEqual(world.reservedWorkers, tick < 120 || tick == 180 ? 1 : 0, "tick \(tick)")
            try VehicleController.apply(&reference, in: serial, seconds: 1 / 60,
                                        frictionAtContact: { _, _ in 1 }, lateralResistance: 2_000)
            try serial.step(seconds: 1 / 60)
            for (actual, expected) in zip(cars, reference) {
                XCTAssertEqual(try world.bodyMotion(of: actual.chassis), try serial.bodyMotion(of: expected.chassis))
                XCTAssertEqual(actual.controller.wheels.map(\.localPose), expected.controller.wheels.map(\.localPose))
            }
        }
    }

    func testFullBatchWithAirborneAndSupportedChassis() throws {
        let limit = VehicleController.maximumBatchCount
        let (world, first, template) = try fixture(capacity: limit + 1)
        var entries = [VehicleController.Entry]()
        for index in 0..<limit {
            let center = SIMD3<Float>(Float(index % 8) * 4, index.isMultiple(of: 2) ? 0.8 : 5, Float(index / 8) * 4)
            let body = index == 0 ? first : try world.createBox(position: center, halfExtent: [0.8, 0.2, 1.2],
                                                               motion: .dynamic, mass: 1_000)
            entries.append(.init(id: UInt64(index), chassis: body, controller: template, input: .init(throttle: 1)))
        }
        let contacts = try VehicleController.apply(&entries, in: world, seconds: 1.0 / 60,
            frictionAtContact: { _, _ in 1 }, lateralResistance: 2_000)
        XCTAssertEqual(contacts, 4 * ((limit + 1) / 2))
        for entry in entries {
            let motion = try world.bodyMotion(of: entry.chassis)
            XCTAssertEqual(motion.linearVelocity.y > 0, entry.id.isMultiple(of: 2))
            XCTAssertTrue(entry.controller.wheels.allSatisfy { $0.drivetrain.angularVelocity > 0 })
        }
    }

    func testNativeRejectionOfLastChassisLeavesFirstUntouched() throws {
        let (world, first, template) = try fixture(capacity: 3)
        // The wheel inputs are valid but would drive this light chassis beyond the native motion limits.
        let light = try world.createBox(position: [4, 0.8, 0], halfExtent: [0.8, 0.2, 1.2],
                                        motion: .dynamic, mass: 0.05)
        var cars = [first, light].enumerated().map {
            VehicleController.Entry(id: UInt64($0.offset), chassis: $0.element, controller: template, input: .init(throttle: 1))
        }
        let before = try cars.map { try world.bodyMotion(of: $0.chassis) }
        func commit() throws -> Int {
            try VehicleController.apply(&cars, in: world, seconds: 1.0 / 60,
                                        frictionAtContact: { _, _ in 1 }, lateralResistance: 2_000)
        }
        XCTAssertThrowsError(try commit()) { XCTAssertEqual($0 as? PhysicsError, .simulationFailed) }
        XCTAssertEqual(try cars.map { try world.bodyMotion(of: $0.chassis) }, before)
        for car in cars { XCTAssertEqual(car.controller.wheels.map(\.localPose), template.wheels.map(\.localPose)) }
        try world.remove(light)
        cars.removeLast()
        XCTAssertEqual(try commit(), 4)
        try world.step(seconds: 1.0 / 60)
    }

    func testContactSamplesUsePreImpulseSlipAndCommitTogether() throws {
        let (world, chassis, template) = try fixture()
        var car = template
        XCTAssertTrue(car.wheels.allSatisfy { $0.contact == nil })
        try world.applyImpulse([1_000, 0, 2_000], to: chassis)
        try car.apply(in: world, chassis: chassis, seconds: 1.0 / 60,
                      input: .init(throttle: 1), friction: 2, lateralResistance: 2_000)
        for wheel in car.wheels {
            let hit = try XCTUnwrap(wheel.contact)
            XCTAssertEqual(hit.position.y, 0, accuracy: 0.0001)
            XCTAssertEqual(hit.normal.y, 1, accuracy: 0.0001)
            XCTAssertEqual(hit.normalLoad, 1_250, accuracy: 0.1)
            XCTAssertEqual(hit.friction, 1)
            XCTAssertEqual(hit.longitudinalSlip, -2, accuracy: 0.0001)
            XCTAssertEqual(hit.lateralSlip, 1, accuracy: 0.0001)
            XCTAssertEqual(wheel.suspensionLength, 0.45, accuracy: 0.0001)
        }
        let samples = car.wheels.map(\.contact)
        var count = 0
        XCTAssertThrowsError(try car.apply(in: world, chassis: chassis, seconds: 1.0 / 60,
            input: .disconnected, frictionAtContact: { _ in
                count += 1
                return count == 4 ? .nan : 0.25
            }, lateralResistance: 2_000))
        XCTAssertEqual(count, 4)
        XCTAssertEqual(car.wheels.map(\.contact), samples)
        let empty = try PhysicsWorld(maxBodies: 1)
        let floating = try empty.createBox(position: [0, 10, 0], halfExtent: [1, 1, 1], motion: .dynamic)
        try car.apply(in: empty, chassis: floating, seconds: 1.0 / 60,
                      input: .disconnected, friction: 1, lateralResistance: 2_000)
        XCTAssertTrue(car.wheels.allSatisfy { $0.contact == nil && $0.suspensionLength == 0.5 })
    }

    func testMovingChassisRoundTripPreservesVelocityAndWheelPhase() throws {
        let (world, body, template) = try fixture()
        var vehicle = template
        for _ in 0..<40 {
            try vehicle.apply(in: world, chassis: body, seconds: 1.0 / 60,
                input: .init(throttle: 1, steering: 0.25), friction: 1, lateralResistance: 2_000)
            try world.step(seconds: 1.0 / 60)
        }
        let state = try world.bodyMotion(of: body)
        XCTAssertGreaterThan(simd_length(state.angularVelocity), 0.01)
        XCTAssertGreaterThan(simd_length(state.linearVelocity), 1)
        let bytes = vehicle.checkpoint(motion: state, vehicleID: 8, configurationID: 2, tick: 40)
        XCTAssertEqual(bytes.count, 420)
        XCTAssertTrue(vehicle.wheels.allSatisfy { $0.contact != nil })
        let reset = try vehicle.restoring(bytes, vehicleID: 8, configurationID: 2, tick: 40)
        XCTAssertTrue(reset.controller.wheels.allSatisfy { $0.contact == nil })
        let saved = try template.restoring((Data([0]) + bytes).dropFirst(), vehicleID: 8, configurationID: 2, tick: 40)
        XCTAssertEqual(saved.motion, state)
        XCTAssertEqual(saved.controller.wheels.map(\.localPose), vehicle.wheels.map(\.localPose))
        XCTAssertEqual(saved.controller.checkpoint(motion: saved.motion, vehicleID: 8, configurationID: 2, tick: 40), bytes)
        let fresh = try PhysicsWorld(maxBodies: 1)
        XCTAssertThrowsError(try fresh.bodyMotion(of: body))
        XCTAssertThrowsError(try fresh.createDynamicBox(restoring: saved.motion, halfExtent: .zero, mass: 1_000))
        let copy = try fresh.createDynamicBox(restoring: saved.motion, halfExtent: [0.8, 0.2, 1.2], mass: 1_000)
        let actual = try fresh.bodyMotion(of: copy)
        XCTAssertEqual(actual.linearVelocity, state.linearVelocity)
        XCTAssertEqual(actual.angularVelocity, state.angularVelocity)
        XCTAssertEqual(actual.transform.position, state.transform.position)
        XCTAssertLessThan(simd_distance(actual.transform.rotation, state.transform.rotation), 0.00001)
    }

    func testVehicleRecordRejectsMismatchedAndInvalidMotionWithoutMutation() throws {
        let (world, body, template) = try fixture()
        let bytes = try template.checkpoint(motion: world.bodyMotion(of: body), vehicleID: 42, configurationID: 1, tick: 0)
        func restore(_ data: Data) throws -> PhysicsWorld.BodyMotion {
            try template.restoring(data, vehicleID: 42, configurationID: 1, tick: 0).motion
        }
        for size in 0..<bytes.count { XCTAssertThrowsError(try restore(bytes.prefix(size))) }
        XCTAssertThrowsError(try restore(bytes + Data([0])))
        for index in [0, 8, 16, 24, 32, 287] {
            var corrupt = bytes
            corrupt[index] ^= 1
            XCTAssertThrowsError(try restore(corrupt))
        }
        func replacing(_ offset: Int, _ values: [Float]) -> Data {
            var changed = bytes
            for (index, value) in values.enumerated() {
                let start = offset + 4 * index
                withUnsafeBytes(of: value.bitPattern.bigEndian) { changed.replaceSubrange(start..<(start + 4), with: $0) }
            }
            return changed
        }
        for (offset, values): (Int, [Float]) in [
            (288, [.nan]), (300, [0, 0, 0, 0]),
            (300, [Float(bitPattern: 0x393cbe62), 0, 0, Float(bitPattern: 0x3f7fbe6e)]),
            (316, [400, 400, 0]), (328, [40, 25, 0]), (328, [47.2, 0, 0]), (340, [-1]), (344, [0.1]),
            (348, [2001]), (352, [.infinity]), (400, [0.6]), (408, [.nan])
        ] {
            XCTAssertThrowsError(try restore(replacing(offset, values)), "offset \(offset)")
        }
        XCTAssertEqual(try restore(bytes), try world.bodyMotion(of: body))
    }

    func testWheelPoseTracksSuspensionSteeringAndFreeSpinWithoutResampling() throws {
        let (world, body, initial) = try fixture()
        var car = initial
        let dt: Float = 1.0 / 60
        let input = WheelDrivetrain.Input(throttle: 1, steering: 0.5)
        XCTAssertEqual(try car.apply(in: world, chassis: body, seconds: dt, input: input,
                                     friction: 1, lateralResistance: 2_000), 4)
        for wheel in car.wheels {
            let pose = wheel.localPose
            XCTAssertEqual(pose.position.y, -0.45, accuracy: 0.0001)
            let q = simd_quatf(vector: pose.rotation)
            let axle = q.act([1, 0, 0])
            XCTAssertEqual(axle.z, wheel.steers ? -sin(0.2) : 0, accuracy: 0.00001)
            XCTAssertEqual(q.act([0, 1, 0]).y, cos(wheel.drivetrain.angularVelocity * dt), accuracy: 0.00001)
        }
        let air = try PhysicsWorld(maxBodies: 1, gravity: .zero)
        let floating = try air.createBox(position: [0, 20, 0], halfExtent: [0.8, 0.2, 1.2], motion: .dynamic, mass: 1_000)
        var radians: Double = 0
        var airborne = initial
        for _ in 0..<120 {
            XCTAssertEqual(try airborne.apply(in: air, chassis: floating, seconds: dt,
                input: .init(throttle: 1), friction: 1, lateralResistance: 0), 0)
            radians += Double(airborne.wheels[0].drivetrain.angularVelocity) * Double(dt)
        }
        let wheel = airborne.wheels[0].localPose
        XCTAssertEqual(wheel.position.y, -0.5)
        XCTAssertEqual(simd_quatf(vector: wheel.rotation).act([0, 1, 0]).z, Float(sin(radians)), accuracy: 0.00001)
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
            XCTAssertEqual(vehicle.wheels.map(\.localPose), initial.wheels.map(\.localPose))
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
    func testOccupantInputRefusesStaleOrEmptySeatAndUsesDisconnectedPolicy() throws {
        let (world, chassis, initial) = try fixture()
        var vehicle = initial
        let driver = try world.createCapsuleCharacter(feet: [2.5, 0, 0], radius: 0.3, cylinderHalfHeight: 0.6)
        let before = try world.bodyMotion(of: chassis)
        let control = WheelDrivetrain.Input(throttle: 1)
        XCTAssertThrowsError(try vehicle.applyOccupantInput(in: world, chassis: chassis,
            expectedDriver: driver, seconds: 1 / 60, input: control, friction: 1, lateralResistance: 1))
        XCTAssertThrowsError(try vehicle.applyOccupantInput(in: world, chassis: chassis,
            expectedDriver: nil, seconds: 1 / 60, input: control, friction: 1, lateralResistance: 1))
        XCTAssertEqual(try world.bodyMotion(of: chassis), before)
        XCTAssertTrue(try world.enterVehicle(chassis, character: driver, seatFeet: [0, -0.8, 0], maximumDistance: 3))
        XCTAssertThrowsError(try vehicle.applyOccupantInput(in: world, chassis: chassis,
            expectedDriver: nil, seconds: 1 / 60, input: nil, friction: 1, lateralResistance: 1))
        let contacts = try vehicle.applyOccupantInput(in: world, chassis: chassis,
            expectedDriver: driver, seconds: 1 / 60, input: nil, friction: 1, lateralResistance: 1)
        XCTAssertGreaterThan(contacts, 0)
        XCTAssertEqual(try world.driver(of: chassis), driver)
    }

    func testSeatLeaseRejectsPriorAdmissionOfSameDriver() throws {
        let (world, chassis, initial) = try fixture()
        var vehicle = initial
        let driver = try world.createCapsuleCharacter(feet: [2.5, 0, 0], radius: 0.3, cylinderHalfHeight: 0.6)
        let anchor = SIMD3<Float>(0, -0.8, 0)
        let side = SIMD3<Float>(2.5, 0, 0)
        XCTAssertNil(try world.vehicleSeatLease(of: chassis))
        XCTAssertTrue(try world.enterVehicle(chassis, character: driver, seatFeet: anchor, maximumDistance: 3))
        let first = try XCTUnwrap(world.vehicleSeatLease(of: chassis))
        XCTAssertNil(try world.exitVehicle(chassis, character: driver, offsets: [[0.1, 0, 0]], maximumDistance: 3))
        XCTAssertEqual(try world.vehicleSeatLease(of: chassis), first)
        XCTAssertNotNil(try world.exitVehicle(chassis, character: driver, offsets: [side], maximumDistance: 3))
        XCTAssertNil(try world.vehicleSeatLease(of: chassis))
        XCTAssertTrue(try world.enterVehicle(chassis, character: driver, seatFeet: anchor, maximumDistance: 3))
        let second = try XCTUnwrap(world.vehicleSeatLease(of: chassis))
        XCTAssertNotEqual(second, first)
        XCTAssertEqual(first.driver, second.driver)
        XCTAssertEqual(first.chassis, second.chassis)
        let before = try world.bodyMotion(of: chassis)
        XCTAssertThrowsError(try vehicle.applyOccupantInput(in: world, chassis: chassis,
            expectedLease: first, seconds: 1 / 60, input: .init(throttle: 1), friction: 1, lateralResistance: 1))
        XCTAssertEqual(try world.bodyMotion(of: chassis), before)
        XCTAssertThrowsError(try vehicle.applyOccupantInput(in: world, chassis: chassis,
            expectedLease: nil, seconds: 1 / 60, input: nil, friction: 1, lateralResistance: 1))
        XCTAssertGreaterThan(try vehicle.applyOccupantInput(in: world, chassis: chassis,
            expectedLease: second, seconds: 1 / 60, input: nil, friction: 1, lateralResistance: 1), 0)
    }

    func testEmptySeatNeutralBrakeMatchesExistingPolicy() throws {
        let (worldA, chassisA, initialA) = try fixture()
        let (worldB, chassisB, initialB) = try fixture()
        var a = initialA, b = initialB
        _ = try a.applyOccupantInput(in: worldA, chassis: chassisA, expectedDriver: nil,
            seconds: 1 / 60, input: nil, friction: 1, lateralResistance: 1)
        _ = try b.apply(in: worldB, chassis: chassisB, seconds: 1 / 60, input: .disconnected,
                        friction: 1, lateralResistance: 1)
        XCTAssertEqual(try worldA.bodyMotion(of: chassisA), try worldB.bodyMotion(of: chassisB))
        XCTAssertEqual(a.wheels.map(\.contact), b.wheels.map(\.contact))
    }
}
