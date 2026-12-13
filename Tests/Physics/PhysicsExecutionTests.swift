@testable import AegisPhysics
import XCTest

final class PhysicsExecutionTests: XCTestCase {
    private let arena = PhysicsWorld.scratchAllocatorCapacityBytesPerWorld

    func testReservationFailureAndCloneRecovery() throws {
        XCTAssertThrowsError(try PhysicsScratchBudget(limitBytes: -1))
        let tooSmall = try PhysicsScratchBudget(limitBytes: arena - 1)
        XCTAssertThrowsError(try PhysicsWorld(maxBodies: 1, scheduling: .serial, scratchBudget: tooSmall)) {
            XCTAssertEqual($0 as? PhysicsError, .capacityReached)
        }
        XCTAssertEqual(tooSmall.reservedBytes, 0)
        XCTAssertEqual(tooSmall.snapshot.peakReservedBytes, 0)
        XCTAssertEqual(tooSmall.snapshot.rejectedAdmissions, 1)
        let shared = try PhysicsScratchBudget(limitBytes: 2 * arena)
        var parent: PhysicsWorld? = try PhysicsWorld(maxBodies: 2, scheduling: .serial, scratchBudget: shared)
        var child: PhysicsWorld? = try XCTUnwrap(parent).clone().world
        XCTAssertEqual(shared.reservedBytes, 2 * arena)
        XCTAssertThrowsError(try XCTUnwrap(child).clone()) {
            XCTAssertEqual($0 as? PhysicsError, .capacityReached)
        }
        XCTAssertEqual(shared.snapshot.limitBytes, 2 * arena)
        XCTAssertEqual(shared.snapshot.reservedBytes, 2 * arena)
        XCTAssertEqual(shared.snapshot.peakReservedBytes, 2 * arena)
        XCTAssertEqual(shared.snapshot.rejectedAdmissions, 1)
        try XCTUnwrap(parent).step(seconds: 1 / 60)
        child = nil
        XCTAssertEqual(shared.reservedBytes, arena)
        child = try XCTUnwrap(parent).clone().world
        parent = nil
        XCTAssertEqual(shared.reservedBytes, arena)
        try XCTUnwrap(child).step(seconds: 1 / 60)
        child = nil
        XCTAssertEqual(shared.reservedBytes, 0)
        XCTAssertEqual(shared.snapshot.peakReservedBytes, 2 * arena)
        XCTAssertEqual(shared.snapshot.rejectedAdmissions, 1)
    }

    func testGlobalAdmissionFailureReleasesLocalReservation() throws {
        let worlds = try (0..<PhysicsWorld.maximumActiveWorlds).map { _ in try PhysicsWorld(maxBodies: 1) }
        let budget = try PhysicsScratchBudget(limitBytes: arena)
        try withExtendedLifetime(worlds) {
            XCTAssertThrowsError(try PhysicsWorld(maxBodies: 1, scheduling: .serial, scratchBudget: budget))
            XCTAssertEqual(budget.reservedBytes, 0)
            XCTAssertEqual(budget.snapshot.peakReservedBytes, arena)
            XCTAssertEqual(budget.snapshot.rejectedAdmissions, 0)
        }
    }

    func testAdaptivePolicy() throws {
        let policy = PhysicsScheduling.adaptive(maxWorkers: 3, minimumActiveBodies: 64)
        XCTAssertEqual(policy.workerLimit(processors: 2, lowPower: false, thermal: .nominal), 0)
        XCTAssertEqual(policy.workerLimit(processors: 4, lowPower: false, thermal: .fair), 2)
        XCTAssertEqual(policy.workerLimit(processors: 12, lowPower: false, thermal: .nominal), 3)
        XCTAssertEqual(policy.workerLimit(processors: 12, lowPower: true, thermal: .nominal), 0)
        XCTAssertEqual(policy.workerLimit(processors: 12, lowPower: false, thermal: .serious), 0)
        XCTAssertThrowsError(try PhysicsWorld(maxBodies: 1, scheduling: .adaptive(maxWorkers: 5, minimumActiveBodies: 1)))
        XCTAssertThrowsError(try PhysicsWorld(maxBodies: 1, scheduling: .adaptive(maxWorkers: 1, minimumActiveBodies: 0)))
    }

    func testWorkerSlotsAndFallback() throws {
        let policy = PhysicsScheduling.adaptive(maxWorkers: 4, minimumActiveBodies: 2)
        var worlds = try (0..<5).map { _ in try PhysicsWorld(maxBodies: 3, scheduling: policy) }
        XCTAssertLessThanOrEqual(worlds.reduce(0) { $0 + $1.reservedWorkers }, 4)
        XCTAssertEqual(worlds.last?.reservedWorkers, 0)
        let original = worlds[0].reservedWorkers
        worlds.removeAll()
        let world = try PhysicsWorld(maxBodies: 3, scheduling: policy)
        XCTAssertEqual(world.reservedWorkers, original)
        _ = try world.createSphere(position: [0, 4, 0], radius: 0.3, motion: .dynamic)
        try world.step(seconds: 1 / 60, workerLimit: 4)
        XCTAssertEqual(world.lastStepWorkerCount, 0)
        _ = try world.createSphere(position: [1, 4, 0], radius: 0.3, motion: .dynamic)
        for limit in [4, 0, 4] {
            try world.step(seconds: 1 / 60, workerLimit: limit)
            XCTAssertEqual(world.lastStepWorkerCount, limit == 0 ? 0 : original)
        }
        let copy = try world.clone().world
        XCTAssertEqual(copy.scheduling, policy)
        XCTAssertLessThanOrEqual(copy.reservedWorkers + world.reservedWorkers, 4)
        try copy.step(seconds: 1 / 60)
    }

    func testSustainedPressureReleasesAndReadmitsWorkers() throws {
        let policy = PhysicsScheduling.adaptive(maxWorkers: 1, minimumActiveBodies: 1)
        let world = try PhysicsWorld(maxBodies: 1, scheduling: policy)
        _ = try world.createSphere(position: [0, 100, 0], radius: 0.5, motion: .dynamic)
        // Inject a one-worker ceiling to cover both states even on low-power hosts.
        for _ in 0..<60 { try world.step(seconds: 1 / 60, workerLimit: 1) }
        XCTAssertEqual(world.reservedWorkers, 1)
        for _ in 0..<59 { try world.step(seconds: 1 / 60, workerLimit: 0) }
        XCTAssertEqual(world.lastStepWorkerCount, 0)
        XCTAssertEqual(world.reservedWorkers, 1)
        try world.step(seconds: 1 / 60, workerLimit: 0)
        XCTAssertEqual(world.reservedWorkers, 0)
        for _ in 0..<59 { try world.step(seconds: 1 / 60, workerLimit: 1) }
        XCTAssertEqual(world.reservedWorkers, 0)
        try world.step(seconds: 1 / 60, workerLimit: 1)
        XCTAssertEqual(world.lastStepWorkerCount, 1)
        XCTAssertEqual(world.reservedWorkers, 1)
    }

    func testActiveContactReplay() throws {
        func run(_ policy: PhysicsScheduling) throws -> [SIMD3<Float>] {
            let world = try PhysicsWorld(maxBodies: 129, scheduling: policy)
            _ = try world.createBox(position: [0, -0.5, 0], halfExtent: [20, 0.5, 20], motion: .stationary)
            var bodies: [PhysicsBody] = []
            for i in 0..<128 {
                let p = SIMD3<Float>(Float(i % 8), 0.3 + Float(i / 64) * 0.51, Float((i / 8) % 8))
                bodies.append(try world.createSphere(position: p, radius: 0.25, motion: .dynamic))
            }
            var times: [UInt64] = []
            var parallelSteps = 0
            for i in 0..<240 {
                if i.isMultiple(of: 20) {
                    for body in bodies { try world.applyImpulse([0, 0.5, 0], to: body) }
                }
                let start = DispatchTime.now().uptimeNanoseconds
                try world.step(seconds: 1 / 60)
                let elapsed = DispatchTime.now().uptimeNanoseconds - start
                if i >= 60 { times.append(elapsed) }
                if world.lastStepWorkerCount > 0 { parallelSteps += 1 }
            }
            times.sort()
            print("128 bodies, policy=\(policy), workers=\(world.reservedWorkers), parallel=\(parallelSteps)/240, p95_ns=\(times[170]), scratch=\(world.peakScratchBytes)")
            XCTAssertLessThanOrEqual(world.peakScratchBytes, arena)
            return try bodies.map { try world.transform(of: $0).position }
        }
        let baseline = try run(.serial)
        let adaptive = try run(.adaptive(maxWorkers: 2, minimumActiveBodies: 64))
        for (a, b) in zip(baseline, adaptive) {
            XCTAssertEqual(a.x, b.x, accuracy: 0.001)
            XCTAssertEqual(a.y, b.y, accuracy: 0.001)
            XCTAssertEqual(a.z, b.z, accuracy: 0.001)
            XCTAssertGreaterThan(b.y, 0.19)
        }
    }
}
