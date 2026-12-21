import AegisPhysics
import Foundation
import simd

extension InteractionSimulation {
    static func verifyVehicleSeats() throws {
        let world = try PhysicsWorld(maxBodies: 3)
        _ = try world.createBox(position: [0, -0.5, 0], halfExtent: [10, 0.5, 10], motion: .stationary)
        let car = try world.createBox(position: [0, 0.8, 0], halfExtent: [0.8, 0.2, 1.2],
                                      motion: .dynamic, mass: 1_000)
        var wheels = try crossingVehicle()
        func idle() throws {
            try wheels.apply(in: world, chassis: car, seconds: 1.0 / 60, input: .disconnected,
                             friction: 1, lateralResistance: 2_000)
            try world.step(seconds: 1.0 / 60)
        }
        for _ in 0..<120 { try idle() }
        let pedestrian = try world.createCapsuleCharacter(feet: [2.5, 0, 0], radius: 0.3, cylinderHalfHeight: 0.6)
        func enter() throws -> Bool {
            try world.enterVehicle(car, character: pedestrian, seatFeet: [0, -0.75, 0], maximumDistance: 3)
        }
        func wall(_ side: Float) throws -> PhysicsBody {
            try world.createBox(position: [1.5 * side, 1, 0], halfExtent: [0.05, 1, 1], motion: .stationary)
        }
        var elapsed = [UInt64]()
        for cycle in 0..<32 {
            let start = DispatchTime.now().uptimeNanoseconds
            let side: Float = cycle.isMultiple(of: 2) ? 1 : -1
            let offset = SIMD3<Float>(2.5 * side, 0, 0)
            let barrier = try wall(side)
            let before = try world.characterState(of: pedestrian)
            guard try world.isCapsuleClear(feet: before.transform.position, radius: 0.3, cylinderHalfHeight: 0.6),
                  try !enter(), try world.characterState(of: pedestrian) == before,
                  try world.driver(of: car) == nil else { throw Failure.verificationFailed }
            try world.remove(barrier)
            guard try enter(), try world.driver(of: car) == pedestrian else { throw Failure.verificationFailed }
            do {
                try world.moveCharacter(pedestrian, horizontalVelocity: [1, 0, 0], headingRadians: 0, seconds: 1.0 / 60)
                throw Failure.verificationFailed
            } catch PhysicsError.invalidCharacter {}
            try idle()
            let blocker = try wall(side)
            guard try world.exitVehicle(car, character: pedestrian, offsets: [offset], maximumDistance: 3) == nil,
                  try world.driver(of: car) == pedestrian else { throw Failure.verificationFailed }
            do {
                try world.remove(car)
                throw Failure.verificationFailed
            } catch PhysicsError.invalidInput {}
            guard let landing = try world.exitVehicle(car, character: pedestrian, offsets: [offset, -offset],
                                                       maximumDistance: 3),
                  abs(landing.x + offset.x) < 0.01, try world.driver(of: car) == nil,
                  try world.characterState(of: pedestrian).transform.position == landing else {
                throw Failure.verificationFailed
            }
            try world.remove(blocker)
            try world.moveCharacter(pedestrian, horizontalVelocity: .zero, headingRadians: 0, seconds: 1.0 / 60)
            elapsed.append(DispatchTime.now().uptimeNanoseconds - start)
        }
        try world.remove(car)
        do {
            _ = try enter()
            throw Failure.verificationFailed
        } catch PhysicsError.invalidBody {}
        try world.removeCharacter(pedestrian)
        let p95 = elapsed.sorted()[30]
        guard p95 < 10_000_000 else { throw Failure.verificationFailed }
        print("Vehicle seats", elapsed.count, "blocked entries, exits and unloads, alternate exits, p95_ns", p95)
    }
}
