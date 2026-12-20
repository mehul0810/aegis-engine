import AegisPhysics
import XCTest

final class ContactDeliveryTests: XCTestCase {
    func testRemovalAndReuseRetainOriginalContactIdentity() throws {
        let world = try PhysicsWorld(maxBodies: 2)
        XCTAssertThrowsError(try world.enableContactEvents(capacity: 4097))
        try world.enableContactEvents()
        XCTAssertThrowsError(try world.enableContactEvents())
        let floor = try world.createBox(position: [0, -0.5, 0], halfExtent: [2, 0.5, 2], motion: .stationary)
        let ball = try world.createSphere(position: [0, 0.49, 0], radius: 0.5, motion: .dynamic)
        try world.step(seconds: 1 / 60)
        var received: [PhysicsContact] = []
        let lost = try world.dispatchContactEvents { event in
            received.append(event)
            _ = try? world.transform(of: floor)
        }
        XCTAssertEqual(lost, 0)
        XCTAssertEqual(received.map(\.phase), [.began])
        try world.step(seconds: 1 / 60)
        XCTAssertEqual(try world.drainContactEvents().events.map(\.phase), [.persisted])
        try world.remove(ball)
        _ = try world.createSphere(position: [8, 0, 0], radius: 0.5, motion: .dynamic)
        try world.step(seconds: 1 / 60)
        let end = try XCTUnwrap(world.drainContactEvents().events.first)
        XCTAssertEqual(end.phase, .ended)
        XCTAssertEqual(Set([end.first, end.second]), Set([floor, ball]))
    }

    func testOverflowDiscardsWholeBatchThenRecovers() throws {
        let world = try PhysicsWorld(maxBodies: 3, gravity: .zero)
        try world.enableContactEvents(capacity: 1)
        _ = try world.createBox(position: .zero, halfExtent: [4, 1, 1], motion: .queryOnly)
        _ = try world.createSphere(position: [-2, 0, 0], radius: 0.5, motion: .dynamic)
        let other = try world.createSphere(position: [2, 0, 0], radius: 0.5, motion: .dynamic)
        try world.step(seconds: 0.01)
        let lost = try world.dispatchContactEvents { _ in XCTFail("Partial batch") }
        XCTAssertEqual(lost, 2)
        try world.remove(other)
        try world.step(seconds: 0.01)
        _ = try world.drainContactEvents()
        try world.step(seconds: 0.01)
        XCTAssertEqual(try world.drainContactEvents().events.map(\.isSensor), [true])
    }

    func testDenseContactOverflowThenRebaselineAfterBodiesAreRemoved() throws {
        // A large sensor observes 48 spatially separated bodies. Limit delivery
        // to eight events to exercise whole-batch rejection during dense contact.
        let world = try PhysicsWorld(maxBodies: 49, gravity: .zero)
        try world.enableContactEvents(capacity: 8)
        let sensor = try world.createBox(position: .zero, halfExtent: [50, 1, 1], motion: .queryOnly)
        var bodies: [PhysicsBody] = []
        for index in 0..<48 {
            bodies.append(try world.createSphere(position: [Float(index * 2 - 47), 0, 0],
                                                 radius: 0.25, motion: .dynamic))
        }
        try world.step(seconds: 0.01)
        let first = try world.drainContactEvents()
        XCTAssertTrue(first.events.isEmpty)
        XCTAssertEqual(first.discardedCount, 48)

        for body in bodies.dropLast(8) { try world.remove(body) }
        // Ended events for removed bodies exceed the capacity again. Do not
        // apply an incomplete stream of begins, persists, or ends.
        try world.step(seconds: 0.01)
        let transition = try world.drainContactEvents()
        XCTAssertTrue(transition.events.isEmpty)
        XCTAssertGreaterThanOrEqual(transition.discardedCount, 40)

        try world.step(seconds: 0.01)
        let recovered = try world.drainContactEvents()
        XCTAssertEqual(recovered.discardedCount, 0)
        XCTAssertEqual(recovered.events.count, 8)
        XCTAssertTrue(recovered.events.allSatisfy { $0.phase == .persisted && $0.isSensor })
        let observed = Set(recovered.events.flatMap { [$0.first, $0.second] })
        XCTAssertEqual(observed, Set(bodies.suffix(8)).union([sensor]))
    }

    func testDenseContactsSurviveScratchRecoveryWithoutDuplicateTick() throws {
        let world = try PhysicsWorld(maxBodies: 13, gravity: .zero)
        try world.enableContactEvents(capacity: 16)
        let sensor = try world.createBox(position: .zero, halfExtent: [15, 1, 1], motion: .queryOnly)
        var bodies: [PhysicsBody] = []
        for index in 0..<12 {
            bodies.append(try world.createSphere(position: [Float(index * 2 - 11), 0, 0],
                                                 radius: 0.25, motion: .dynamic))
        }
        try world.reserveScratchOverflow()
        try world.setScratchWorkingLimit(bytes: 1)
        try world.step(seconds: 0.01)
        let first = try world.drainContactEvents()
        XCTAssertEqual(first.discardedCount, 0)
        XCTAssertEqual(first.events.count, 12)
        XCTAssertTrue(first.events.allSatisfy { $0.step == 1 && $0.phase == .began })
        let before = try bodies.map { try world.transform(of: $0) }

        XCTAssertThrowsError(try world.step(seconds: 0.01)) {
            XCTAssertEqual($0 as? PhysicsError, .capacityReached)
        }
        XCTAssertEqual(try bodies.map { try world.transform(of: $0) }, before)
        let blocked = try world.drainContactEvents()
        XCTAssertEqual(blocked.discardedCount, 0)
        XCTAssertTrue(blocked.events.isEmpty)

        try world.setScratchWorkingLimit(bytes: world.peakScratchBytes)
        try world.step(seconds: 0.01)
        let resumed = try world.drainContactEvents()
        XCTAssertEqual(resumed.discardedCount, 0)
        XCTAssertEqual(resumed.events.count, 12)
        XCTAssertTrue(resumed.events.allSatisfy { $0.step == 2 && $0.phase == .persisted })
        let observed = Set(resumed.events.flatMap { [$0.first, $0.second] })
        XCTAssertEqual(observed, Set(bodies).union([sensor]))
    }

    func testImpulseStepRefusalKeepsVelocityAndContactTimelineForRetry() throws {
        let world = try PhysicsWorld(maxBodies: 2, gravity: .zero)
        try world.enableContactEvents()
        let sensor = try world.createBox(position: .zero, halfExtent: [2, 2, 2], motion: .queryOnly)
        let ball = try world.createSphere(position: .zero, radius: 0.5, motion: .dynamic)
        try world.step(seconds: 0.01)
        XCTAssertEqual(try world.drainContactEvents().events.map(\.step), [1])
        let before = try world.transform(of: ball)
        try world.setScratchWorkingLimit(bytes: 1)
        for _ in 0..<3 {
            XCTAssertThrowsError(try world.step(seconds: 0.01, applyingImpulse: [1, 0, 0], to: ball)) {
                XCTAssertEqual($0 as? PhysicsError, .capacityReached)
            }
        }
        try world.setScratchWorkingLimit(bytes: PhysicsWorld.scratchAllocatorCapacityBytesPerWorld)
        XCTAssertThrowsError(try world.step(seconds: .nan, applyingImpulse: [1, 0, 0], to: ball)) {
            XCTAssertEqual($0 as? PhysicsError, .invalidInput)
        }
        XCTAssertThrowsError(try world.step(seconds: 0.01, applyingImpulse: [.infinity, 0, 0], to: ball)) {
            XCTAssertEqual($0 as? PhysicsError, .invalidInput)
        }
        XCTAssertThrowsError(try world.step(seconds: 0.01, applyingImpulse: [1, 0, 0], to: sensor)) {
            XCTAssertEqual($0 as? PhysicsError, .requiresDynamicBody)
        }
        // The native velocity cap rejects this finite impulse before the solver runs.
        XCTAssertThrowsError(try world.step(seconds: 0.01, applyingImpulse: [501, 0, 0], to: ball)) {
            XCTAssertEqual($0 as? PhysicsError, .simulationFailed)
        }
        XCTAssertEqual(try world.transform(of: ball), before)
        XCTAssertEqual(try world.velocity(at: .zero, of: ball), .zero)
        XCTAssertTrue(try world.drainContactEvents().events.isEmpty)
        try world.step(seconds: 0.01, applyingImpulse: [1, 0, 0], to: ball)
        XCTAssertEqual(try world.transform(of: ball).position.x, 0.01, accuracy: 0.0001)
        let events = try world.drainContactEvents().events
        XCTAssertEqual(events.map(\.step), [2])
        XCTAssertEqual(events.map(\.phase), [.persisted])
    }

    func testReserveCompletesOnceAndBlocksNextTickUntilRebudgeted() throws {
        let world = try PhysicsWorld(maxBodies: 1, gravity: .zero)
        let ball = try world.createSphere(position: .zero, radius: 0.5, motion: .dynamic)
        try world.applyImpulse([1, 0, 0], to: ball)
        XCTAssertThrowsError(try world.setScratchWorkingLimit(bytes: 0))
        try world.reserveScratchOverflow()
        try world.setScratchWorkingLimit(bytes: 1)
        try world.step(seconds: 0.01)
        XCTAssertGreaterThan(world.peakOverflowBytes, 0)
        XCTAssertTrue(world.needsScratchRecovery)
        XCTAssertThrowsError(try world.clone()) { XCTAssertEqual($0 as? PhysicsError, .capacityReached) }
        let saved = try world.transform(of: ball)
        XCTAssertThrowsError(try world.step(seconds: 0.01)) { XCTAssertEqual($0 as? PhysicsError, .capacityReached) }
        XCTAssertEqual(try world.transform(of: ball), saved)
        try world.setScratchWorkingLimit(bytes: world.peakScratchBytes)
        XCTAssertNoThrow(try world.clone())
        try world.step(seconds: 0.01)
        XCTAssertEqual(try world.transform(of: ball).position.x, 0.02, accuracy: 0.001)
    }

    func testOverflowAdmissionAndCloneReleaseBothCharges() throws {
        let unit = PhysicsWorld.scratchAllocatorCapacityBytesPerWorld
        let budget = try PhysicsScratchBudget(limitBytes: 3 * unit)
        do {
            let world = try PhysicsWorld(maxBodies: 2, scheduling: .serial, scratchBudget: budget)
            try world.reserveScratchOverflow()
            try world.reserveScratchOverflow()
            XCTAssertEqual(budget.reservedBytes, 2 * unit)
            XCTAssertThrowsError(try world.clone())
            XCTAssertEqual(budget.reservedBytes, 2 * unit)
            let second = try PhysicsWorld(maxBodies: 1, scheduling: .serial, scratchBudget: budget)
            XCTAssertThrowsError(try second.reserveScratchOverflow())
            try world.step(seconds: 0.01)
            try second.step(seconds: 0.01)
        }
        XCTAssertEqual(budget.reservedBytes, 0)
    }

    func testRealContactFracturesWithoutDebrisSlots() throws {
        let world = try PhysicsWorld(maxBodies: 2, gravity: .zero)
        try world.enableContactEvents()
        let assembly = try BreakableAssembly(world: world, position: .zero, halfExtent: [1, 1, 1],
            fragments: [.init(offset: .zero, halfExtent: [0.5, 0.5, 0.5], mass: 1)],
            fractureImpulse: 1, fragmentLifetime: 1)
        let ball = try world.createSphere(position: [0, 1.49, 0], radius: 0.5, motion: .dynamic)
        try world.applyImpulse([0, -3, 0], to: ball)
        try world.step(seconds: 0.01)
        let event = try XCTUnwrap(world.drainContactEvents().events.first)
        XCTAssertTrue(try assembly.impact(contact: event, effectiveMass: 1, fragmentGrant: 0))
        XCTAssertFalse(try assembly.impact(contact: event, effectiveMass: 1))
        _ = try world.createSphere(position: .zero, radius: 0.2, motion: .dynamic)
    }
}
