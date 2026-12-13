import Foundation
import AegisPhysics
import XCTest

/// Opt-in synthetic workload. It is not a substitute for a game route or frame timings.
final class PhysicsSoakTests: XCTestCase {
    private struct Run {
        let positions: [SIMD3<Float>]
        let feet: SIMD3<Float>
        let timings: [Double]
        let peak: Int
    }

    private func replay() throws -> Run {
        // Sixteen stacks of four bodies share the same floor.
        let world = try PhysicsWorld(maxBodies: 65)
        _ = try world.createBox(position: [0, -0.5, 0], halfExtent: [20, 0.5, 20], motion: .stationary)
        var bodies: [PhysicsBody] = []
        for index in 0..<64 {
            let x = Float(index % 4) * 0.52 - 4
            let z = Float((index / 4) % 4) * 0.52 - 4
            let y = Float(index / 16) * 0.51 + 0.26
            if index.isMultiple(of: 2) {
                bodies.append(try world.createSphere(position: [x, y, z], radius: 0.25, motion: .dynamic))
            } else {
                bodies.append(try world.createBox(position: [x, y, z], halfExtent: [0.25, 0.25, 0.25],
                                                  motion: .dynamic))
            }
        }
        XCTAssertThrowsError(try world.createSphere(position: .zero, radius: 0.25, motion: .dynamic)) {
            XCTAssertEqual($0 as? PhysicsError, .capacityReached)
        }
        let character = try world.createCapsuleCharacter(feet: [2, 0.02, 2], radius: 0.35,
                                                         cylinderHalfHeight: 0.55, stepHeight: 0.3)
        var timings: [Double] = []
        timings.reserveCapacity(480)
        XCTAssertEqual(world.peakScratchBytes, 0)
        for tick in 0..<600 {
            // Keep the stacks active throughout the measurement window.
            if tick.isMultiple(of: 60) {
                for body in bodies.suffix(16) { try world.applyImpulse([0, 1, 0], to: body) }
            }
            let start = DispatchTime.now().uptimeNanoseconds
            let velocity: SIMD3<Float> = tick >= 120 && tick < 240 ? [0.5, 0, 0] : .zero
            try world.moveCharacter(character, horizontalVelocity: velocity, headingRadians: 0,
                                    jumpSpeed: tick == 300 ? 4 : 0, seconds: 1 / 60)
            try world.step(seconds: 1 / 60)
            if tick >= 120 {
                timings.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
            }
        }
        let state = try world.characterState(of: character)
        XCTAssertEqual(state.groundState, .onGround)
        XCTAssertGreaterThan(state.transform.position.x, 2.7)
        let positions = try bodies.map { try world.transform(of: $0).position }
        for position in positions {
            XCTAssertTrue(position.x.isFinite && position.y.isFinite && position.z.isFinite)
            XCTAssertGreaterThan(position.y, -0.1)
        }
        XCTAssertGreaterThan(world.peakScratchBytes, 0)
        XCTAssertLessThanOrEqual(world.peakScratchBytes, PhysicsWorld.scratchAllocatorCapacityBytesPerWorld)
        return Run(positions: positions, feet: state.transform.position, timings: timings, peak: world.peakScratchBytes)
    }

    func testDenseContactsControllerAndWorldRecreation() throws {
        guard ProcessInfo.processInfo.environment["AEGIS_TEST_PHYSICS_SOAK"] == "1" else {
            throw XCTSkip("Set AEGIS_TEST_PHYSICS_SOAK=1 for the dense-contact replay.")
        }
        let reference = try replay()
        for _ in 0..<2 {
            let next = try replay()
            for (a, b) in zip(reference.positions, next.positions) {
                XCTAssertEqual(a.x, b.x, accuracy: 0.0001)
                XCTAssertEqual(a.y, b.y, accuracy: 0.0001)
                XCTAssertEqual(a.z, b.z, accuracy: 0.0001)
            }
            XCTAssertEqual(reference.feet.x, next.feet.x, accuracy: 0.0001)
            XCTAssertEqual(reference.feet.y, next.feet.y, accuracy: 0.0001)
            XCTAssertEqual(reference.feet.z, next.feet.z, accuracy: 0.0001)
        }
        let sorted = reference.timings.sorted()
        print("Physics soak: 64 bodies, one controller, 600 steps, 3 recreated worlds, " +
              "first run warm p95=\(sorted[(sorted.count * 95 - 1) / 100]) ms, " +
              "max=\(sorted.last!) ms, 480 measured steps, scratch peak=\(reference.peak) bytes")
    }
}
