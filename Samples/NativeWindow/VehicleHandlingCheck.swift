import AegisPhysics
import Foundation
import simd

extension InteractionSimulation {
    private struct HandlingFrame: Equatable {
        let motion: PhysicsWorld.BodyMotion
        let contacts: [VehicleController.Contact?]
        let lengths: [Float]

        var position: SIMD3<Float> { motion.transform.position }
        var orientation: simd_quatf { simd_quatf(vector: motion.transform.rotation) }
        var speed: Float { simd_length(motion.linearVelocity) }
    }

    static func verifyHandling() throws {
        let dry = try handlingTrace(grip: 1)
        let wet = try handlingTrace(grip: 0.25)
        guard dry.frames.prefix(220) == wet.frames.prefix(220),
              wet.distance > dry.distance + 0.25,
              try handlingTrace(grip: 1).frames == dry.frames,
              try handlingTrace(grip: 0.25).frames == wet.frames else { throw Failure.verificationFailed }
    }

    private static func handlingTrace(grip: Float) throws -> (frames: [HandlingFrame], distance: Float) {
        let world = try PhysicsWorld(maxBodies: 2)
        // Full-width curb, short landing, 5% ramp and a level braking apron.
        let profile: [(Float, Float)] = [(-5, 0), (3, 0), (3, 0.06), (5, 0.06), (10, 0.31), (60, 0.31)]
        let road = profile.flatMap { z, y in [SIMD3<Float>(-30, y, z), SIMD3<Float>(30, y, z)] }
        var indices = [UInt32]()
        for i in 0..<(profile.count - 1) {
            let a = UInt32(i * 2)
            indices += [a, a + 2, a + 1, a + 1, a + 2, a + 3]
        }
        _ = try world.createStaticMesh(position: .zero, vertices: road, indices: indices)
        let chassis = try world.createBox(position: [0, 0.8, 0], halfExtent: [0.8, 0.2, 1.2],
                                          motion: .dynamic, mass: 1_000)
        var car = try crossingVehicle()
        var frames = [HandlingFrame]()
        var elapsed = [UInt64]()
        for tick in 0..<600 {
            let input: WheelDrivetrain.Input = tick < 220 ? .init(throttle: 0.55)
                : (tick < 262 ? .init(steering: 0.55) : .disconnected)
            let start = DispatchTime.now().uptimeNanoseconds
            try car.apply(in: world, chassis: chassis, seconds: 1.0 / 60, input: input,
                          friction: tick < 220 ? 1 : grip, lateralResistance: 2_000)
            try world.step(seconds: 1.0 / 60)
            elapsed.append(DispatchTime.now().uptimeNanoseconds - start)
            frames.append(.init(motion: try world.bodyMotion(of: chassis),
                                contacts: car.wheels.map(\.contact), lengths: car.wheels.map(\.suspensionLength)))
        }
        let contacts = frames.flatMap { $0.contacts.compactMap { $0 } }
        let travel = frames.flatMap(\.lengths)
        let distance = zip(frames.dropFirst(261), frames.dropFirst(262)).reduce(Float.zero) {
            $0 + simd_distance($1.0.position, $1.1.position)
        }
        let heading = frames[261].orientation.act([0, 0, 1]).x
        let longitudinal = contacts.map { abs($0.longitudinalSlip) }.max() ?? .infinity
        let lateral = contacts.map { abs($0.lateralSlip) }.max() ?? .infinity
        let p95 = elapsed.sorted()[569]
        print("Handling", grip, "approach_m", frames[219].position.z, "speed_mps", frames[219].speed,
              "turn_x", heading, "stop_m", distance, "longitudinal_mps", longitudinal, "lateral_mps", lateral,
              "min_length_m", travel.min() ?? 0, "max_length_m", travel.max() ?? 0,
              "contacts", contacts.count, "p95_ns", p95, "peak_scratch_bytes", world.peakScratchBytes)
        guard frames[219].position.z > 11, (5...11).contains(frames[219].speed),
              contacts.contains(where: { $0.normal.z < -0.04 }),
              contacts.contains(where: { abs($0.position.y - 0.06) < 0.001 && $0.position.z < 5 }),
              heading > 0.04, distance < 20, frames.suffix(30).allSatisfy({ $0.speed < 0.15 }),
              frames.allSatisfy({ $0.contacts.compactMap { $0 }.count >= 2 && $0.orientation.act([0, 1, 0]).y > 0.94 }),
              travel.allSatisfy({ (0.15...0.5).contains($0) }), longitudinal < 12, lateral < 5,
              p95 < 10_000_000, world.peakScratchBytes < 4 * 1_024 * 1_024 else { throw Failure.verificationFailed }
        return (frames, distance)
    }
}
