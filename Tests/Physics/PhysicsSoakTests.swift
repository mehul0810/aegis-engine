import Foundation
import AegisPhysics
import XCTest

/// Opt-in synthetic workload. It is not a substitute for a game route or frame timings.
final class PhysicsSoakTests: XCTestCase {
    private struct Run: Sendable {
        let interval: Range<UInt64>
        let contacts: [Int]
        let positions: [SIMD3<Float>]
        let feet: SIMD3<Float>
        let timings: [Double]
        let peak: Int
    }

    private static func replay(steps: Int, observing supplied: PhysicsWorld? = nil) throws -> Run {
        // Sixteen stacks of four bodies share the same floor.
        let extended = steps > 600
        let world = try supplied ?? PhysicsWorld(maxBodies: extended ? 69 : 65)
        let floor = try world.createBox(position: [0, -0.5, 0], halfExtent: [20, 0.5, 20], motion: .stationary)
        if extended {
            // Repeated impacts can roll spheres off the finite floor. Keep
            // them in the workload for the full extended measurement.
            for side: Float in [-19.5, 19.5] {
                _ = try world.createBox(position: [side, 5, 0], halfExtent: [0.5, 5, 20], motion: .stationary)
                _ = try world.createBox(position: [0, 5, side], halfExtent: [19, 5, 0.5], motion: .stationary)
            }
        }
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
        let owners = Set(bodies + [floor])
        var counts = [Int]()
        if supplied != nil { try world.enableContactEvents(capacity: 4096) }
        var timings: [Double] = []
        timings.reserveCapacity(steps - 120)
        XCTAssertEqual(world.peakScratchBytes, 0)
        let begin = DispatchTime.now().uptimeNanoseconds
        for tick in 0..<steps {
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
            if supplied != nil {
                let batch = try world.drainContactEvents()
                XCTAssertEqual(batch.discardedCount, 0)
                XCTAssertTrue(batch.events.allSatisfy {
                    $0.step == UInt64(tick + 1) && $0.first != $0.second &&
                    owners.contains($0.first) && owners.contains($0.second)
                }, "Foreign or mistimed contact at tick \(tick + 1)")
                counts.append(batch.events.count)
            }
        }
        let end = DispatchTime.now().uptimeNanoseconds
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
        return Run(interval: begin..<end, contacts: counts, positions: positions, feet: state.transform.position, timings: timings, peak: world.peakScratchBytes)
    }

    private static func pair(budget: PhysicsScratchBudget) async throws -> (Run, Run) {
        let first = try PhysicsWorld(maxBodies: 65, scheduling: .serial, scratchBudget: budget)
        let second = try PhysicsWorld(maxBodies: 65, scheduling: .serial, scratchBudget: budget)
        XCTAssertEqual(budget.reservedBytes, budget.limitBytes)
        XCTAssertThrowsError(try PhysicsWorld(maxBodies: 65, scheduling: .serial, scratchBudget: budget)) {
            XCTAssertEqual($0 as? PhysicsError, .capacityReached)
        }
        async let left = replay(steps: 600, observing: first)
        async let right = replay(steps: 600, observing: second)
        return try await (left, right)
    }

    @MainActor
    func testConcurrentDenseContactsReleaseAndRestart() async throws {
        guard ProcessInfo.processInfo.environment["AEGIS_TEST_PHYSICS_SOAK"] == "1" else {
            throw XCTSkip("Set AEGIS_TEST_PHYSICS_SOAK=1 for concurrent dense contact replay.")
        }
        let budget = try PhysicsScratchBudget(limitBytes: 2 * PhysicsWorld.scratchAllocatorCapacityBytesPerWorld)
        let reference = try Self.replay(steps: 600, observing: PhysicsWorld(maxBodies: 65))
        XCTAssertGreaterThan(reference.contacts.reduce(0, +), 0)
        for wave in 1...2 {
            let (a, b) = try await Self.pair(budget: budget)
            XCTAssertTrue(a.interval.overlaps(b.interval))
            XCTAssertEqual(budget.snapshot.rejectedAdmissions, UInt64(wave))
            XCTAssertEqual(budget.reservedBytes, 0)
            for run in [a, b] {
                XCTAssertEqual(run.contacts, reference.contacts)
                XCTAssertEqual(run.positions.count, reference.positions.count)
                for (actual, expected) in zip(run.positions + [run.feet], reference.positions + [reference.feet]) {
                    for axis in 0..<3 { XCTAssertEqual(actual[axis], expected[axis], accuracy: 0.0001) }
                }
            }
            print("Concurrent contact wave \(wave): events per world=\(a.contacts.reduce(0, +)), " +
                  "peak reserved=\(budget.snapshot.peakReservedBytes), remaining=\(budget.reservedBytes)")
        }
    }

    func testDenseContactsControllerAndWorldRecreation() throws {
        guard ProcessInfo.processInfo.environment["AEGIS_TEST_PHYSICS_SOAK"] == "1" else {
            throw XCTSkip("Set AEGIS_TEST_PHYSICS_SOAK=1 for the dense-contact replay.")
        }
        // Three minutes of simulated time per world in the extended profile.
        let steps = ProcessInfo.processInfo.environment["AEGIS_TEST_PHYSICS_LONG"] == "1" ? 10_800 : 600
        let reference = try Self.replay(steps: steps)
        for _ in 0..<2 {
            let next = try Self.replay(steps: steps)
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
        print("Physics soak: 64 bodies, one controller, \(steps) steps, 3 recreated worlds, " +
              "first run warm p95=\(sorted[(sorted.count * 95 - 1) / 100]) ms, " +
              "max=\(sorted.last!) ms, \(sorted.count) measured steps, scratch peak=\(reference.peak) bytes")
    }
}
