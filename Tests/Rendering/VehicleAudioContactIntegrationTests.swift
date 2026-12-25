import AegisCore
import AegisPhysics
import simd
import XCTest

/// Numerical control integration only. No device/asset playback or audio
/// generation is needed to compare the accepted wheel telemetry.
final class VehicleAudioContactIntegrationTests: XCTestCase {
    func testCommittedWheelContactsFeedLoadAndSlipPlans() throws {
        let world = try PhysicsWorld(maxBodies: 2)
        _ = try world.createBox(position: [0, -0.5, 0], halfExtent: [100, 0.5, 100], motion: .stationary)
        let chassis = try world.createBox(position: [0, 0.8, 0], halfExtent: [0.8, 0.2, 1.2],
                                          motion: .dynamic, mass: 1_000)
        let suspension = try XCTUnwrap(WheelSuspension(restLength: 0.5, springRate: 25_000,
            damping: 4_000, maximumLoad: 9_000, friction: 1))
        let mounts: [SIMD3<Float>] = [[-0.7, 0, -0.9], [0.7, 0, -0.9], [-0.7, 0, 0.9], [0.7, 0, 0.9]]
        let wheels = try mounts.map { mount in
            let drivetrain = try XCTUnwrap(WheelDrivetrain(radius: 0.35, inertia: 2, driveTorque: 400,
                brakeTorque: 1_200, slipStiffness: 1_000, maximumSteerRadians: 0.4))
            return try XCTUnwrap(VehicleController.Wheel(mount: mount, suspension: suspension,
                drivetrain: drivetrain, steers: false, driven: true))
        }
        var vehicle = try XCTUnwrap(VehicleController(wheels: wheels))
        let catalog = try XCTUnwrap(VehicleAudio.Catalog(loadedEngine: 1, coastingEngine: 2,
            surfaces: [.init(id: 10, dryRolling: 3, wetRolling: 4, drySlip: 5, wetSlip: 6)], fallbackSurface: 10))
        let configuration = try XCTUnwrap(VehicleAudio.Configuration(referenceEngineRPM: 3_000,
            referenceRoadSpeed: 20, referenceSlipSpeed: 4, referenceTotalLoad: 8_000,
            engineGain: 0.6, rollingGain: 0.8, slipGain: 0.6, closedCabinTransmission: 0.25,
            closedCabinCutoffHz: 1_200, transitionTimeConstantSeconds: 0.5))
        var planController = VehicleAudio(configuration: configuration, catalog: catalog)

        // Engine RPM/load and wetness here are explicit authored test values.
        // The simulation owns these in a real consumer; they are not inferred
        // from tire rotation or the coefficient of friction.
        for _ in 0..<2 {
            XCTAssertEqual(try vehicle.apply(in: world, chassis: chassis, seconds: 1.0 / 60,
                input: .init(throttle: 1), friction: 1, lateralResistance: 2_000), 4)
            try world.step(seconds: 1.0 / 60)
        }
        let contacts = try vehicle.wheels.enumerated().compactMap { index, wheel -> VehicleAudio.Contact? in
            guard let sampled = wheel.contact else { return nil }
            return try XCTUnwrap(VehicleAudio.Contact(wheelIndex: index, surfaceID: 10,
                normalLoad: Double(sampled.normalLoad), longitudinalSlip: Double(sampled.longitudinalSlip),
                lateralSlip: Double(sampled.lateralSlip), wetness: 1))
        }
        XCTAssertEqual(contacts.count, 4)
        XCTAssertTrue(contacts.contains { abs($0.longitudinalSlip) > 0 && $0.normalLoad > 0 })
        let motion = try world.bodyMotion(of: chassis)
        let sample = try XCTUnwrap(VehicleAudio.Telemetry(running: true, engineRPM: 1_800,
            driveLoad: 1, groundSpeed: Double(simd_length(motion.linearVelocity)), contacts: contacts))
        let plan = try XCTUnwrap(planController.advance(telemetry: sample, cabinFraction: 0,
            openingFraction: 0, elapsedSeconds: 1.0 / 60))
        XCTAssertEqual(plan.layers.first(where: { $0.role == .loadedEngine })?.gain, 0.6)
        XCTAssertGreaterThan(try XCTUnwrap(plan.layers.first(where: { $0.role == .wetSlip })?.gain), 0)
        XCTAssertEqual(plan.layers.first(where: { $0.role == .drySlip })?.gain, 0)
    }
}
