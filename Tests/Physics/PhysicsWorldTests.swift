import AegisPhysics
import Foundation
import XCTest

private final class PhysicsWorldAdmissionResults: @unchecked Sendable {
    private let lock = NSLock()
    private var worlds: [PhysicsWorld] = []
    private var capacityFailures = 0
    private var unexpectedFailures = 0

    func attemptCreation() {
        do {
            let world = try PhysicsWorld(maxBodies: 1)
            lock.lock()
            worlds.append(world)
            lock.unlock()
        } catch let error as PhysicsError {
            lock.lock()
            if error == .capacityReached {
                capacityFailures += 1
            } else {
                unexpectedFailures += 1
            }
            lock.unlock()
        } catch {
            lock.lock()
            unexpectedFailures += 1
            lock.unlock()
        }
    }

    func counts() -> (worlds: Int, capacityFailures: Int, unexpectedFailures: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (worlds.count, capacityFailures, unexpectedFailures)
    }

    func releaseAll() {
        lock.lock()
        worlds.removeAll()
        lock.unlock()
    }
}

final class PhysicsWorldTests: XCTestCase {
    func testWorldAdmissionIsBoundedAndReopensAfterRelease() throws {
        XCTAssertEqual(PhysicsWorld.maximumActiveWorlds, 8)
        XCTAssertEqual(PhysicsWorld.scratchAllocatorCapacityBytesPerWorld, 16 * 1024 * 1024)

        var worlds: [PhysicsWorld] = []
        for _ in 0..<PhysicsWorld.maximumActiveWorlds {
            worlds.append(try PhysicsWorld(maxBodies: 1))
        }
        XCTAssertThrowsError(try PhysicsWorld(maxBodies: 1)) { error in
            XCTAssertEqual(error as? PhysicsError, .capacityReached)
        }
        XCTAssertThrowsError(try worlds[0].clone()) { error in
            XCTAssertEqual(error as? PhysicsError, .capacityReached)
        }

        worlds.removeFirst()
        let replacement = try PhysicsWorld(maxBodies: 1)
        worlds.removeAll()
        withExtendedLifetime(replacement) {}
    }

    func testConcurrentWorldAdmissionRejectsExcessWorlds() throws {
        let attempts = PhysicsWorld.maximumActiveWorlds * 2
        let results = PhysicsWorldAdmissionResults()

        DispatchQueue.concurrentPerform(iterations: attempts) { _ in
            results.attemptCreation()
        }

        let counts = results.counts()
        XCTAssertEqual(counts.worlds, PhysicsWorld.maximumActiveWorlds)
        XCTAssertEqual(counts.capacityFailures, attempts - PhysicsWorld.maximumActiveWorlds)
        XCTAssertEqual(counts.unexpectedFailures, 0)
        results.releaseAll()

        let replacement = try PhysicsWorld(maxBodies: 1)
        withExtendedLifetime(replacement) {}
    }

    func testRepeatedWorldCreationAndSynchronizedCalls() throws {
        for _ in 0..<24 {
            let world = try PhysicsWorld(maxBodies: 2, gravity: .zero)
            let body = try world.createBox(position: .zero, halfExtent: [0.5, 0.5, 0.5], motion: .dynamic)

            DispatchQueue.concurrentPerform(iterations: 4) { _ in
                for _ in 0..<20 {
                    do {
                        try world.step(seconds: 1 / 60)
                        _ = try world.transform(of: body)
                    } catch {
                        XCTFail("Serialized world operation failed: \(error)")
                    }
                }
            }

            let position = try world.transform(of: body).position
            XCTAssertTrue(position.x.isFinite && position.y.isFinite && position.z.isFinite)
        }
    }

    func testCapsuleCharacterWalksJumpsAndReturnsToGround() throws {
        let world = try PhysicsWorld(maxBodies: 4)
        _ = try world.createBox(position: [0, -0.5, 0], halfExtent: [20, 0.5, 20], motion: .stationary)
        let character = try world.createCapsuleCharacter(feet: [0, 0.02, 0], radius: 0.35,
                                                         cylinderHalfHeight: 0.55, stepHeight: 0.3)
        for _ in 0..<120 {
            try world.moveCharacter(character, horizontalVelocity: .zero, headingRadians: 0, seconds: 1 / 60)
            try world.step(seconds: 1 / 60)
        }
        let grounded = try world.characterState(of: character)
        XCTAssertEqual(grounded.groundState, .onGround)
        XCTAssertEqual(grounded.transform.position.y, 0, accuracy: 0.04)
        XCTAssertGreaterThan(grounded.groundNormal.y, 0.95)

        for _ in 0..<12 {
            try world.moveCharacter(character, horizontalVelocity: [1.5, 0, 0], headingRadians: .pi / 2,
                                    seconds: 1 / 60)
            try world.step(seconds: 1 / 60)
        }
        let walking = try world.characterState(of: character)
        XCTAssertGreaterThan(walking.transform.position.x, grounded.transform.position.x + 0.1)
        XCTAssertEqual(walking.groundState, .onGround)
        XCTAssertGreaterThan(walking.transform.rotation.y, 0.5)

        try world.moveCharacter(character, horizontalVelocity: .zero, headingRadians: .pi / 2,
                                jumpSpeed: 4, seconds: 1 / 60)
        try world.step(seconds: 1 / 60)
        let airborne = try world.characterState(of: character)
        XCTAssertGreaterThan(airborne.transform.position.y, walking.transform.position.y + 0.03)
        XCTAssertEqual(airborne.groundState, .inAir)

        for _ in 0..<120 {
            try world.moveCharacter(character, horizontalVelocity: .zero, headingRadians: .pi / 2, seconds: 1 / 60)
            try world.step(seconds: 1 / 60)
        }
        XCTAssertEqual(try world.characterState(of: character).groundState, .onGround)
    }

    func testCapsuleCharacterClimbsWithinConfiguredStepHeight() throws {
        let world = try PhysicsWorld(maxBodies: 4)
        _ = try world.createBox(position: [0, -0.5, 0], halfExtent: [8, 0.5, 3], motion: .stationary)
        _ = try world.createBox(position: [1.1, 0.1, 0], halfExtent: [0.5, 0.1, 1], motion: .stationary)
        let character = try world.createCapsuleCharacter(feet: [0, 0.02, 0], radius: 0.35,
                                                         cylinderHalfHeight: 0.55, stepHeight: 0.3)
        for _ in 0..<90 {
            try world.moveCharacter(character, horizontalVelocity: [1, 0, 0], headingRadians: .pi / 2,
                                    seconds: 1 / 60)
            try world.step(seconds: 1 / 60)
        }
        let state = try world.characterState(of: character)
        XCTAssertGreaterThan(state.transform.position.x, 1.2)
        XCTAssertEqual(state.transform.position.y, 0.2, accuracy: 0.05)
        XCTAssertEqual(state.groundState, .onGround)
    }

    func testCapsuleCharacterInheritsHorizontalVelocityFromMovingPlatform() throws {
        let world = try PhysicsWorld(maxBodies: 2)
        let platform = try world.createBox(position: [0, -0.25, 0], halfExtent: [3, 0.25, 3],
                                           motion: .kinematic)
        let character = try world.createCapsuleCharacter(feet: [0, 0.02, 0], radius: 0.35,
                                                         cylinderHalfHeight: 0.55)
        for frame in 0..<90 {
            let nextX = Float(frame + 1) / 60
            try world.moveKinematic(platform, to: [nextX, -0.25, 0], seconds: 1 / 60)
            try world.moveCharacter(character, horizontalVelocity: .zero, headingRadians: 0, seconds: 1 / 60)
            try world.step(seconds: 1 / 60)
        }
        let carried = try world.characterState(of: character)
        XCTAssertGreaterThan(carried.transform.position.x, 1.0)
        XCTAssertEqual(carried.groundState, .onGround)
        XCTAssertEqual(carried.transform.position.y, 0, accuracy: 0.05)
    }

    func testCapsuleCharacterRefreshesChangingPlatformVelocity() throws {
        let world = try PhysicsWorld(maxBodies: 2)
        let platform = try world.createBox(position: [0, -0.25, 0], halfExtent: [3, 0.25, 3],
                                           motion: .kinematic)
        let character = try world.createCapsuleCharacter(feet: [0, 0.02, 0], radius: 0.35,
                                                         cylinderHalfHeight: 0.55)
        let seconds: Float = 1 / 60
        for _ in 0..<30 {
            try world.moveCharacter(character, horizontalVelocity: .zero, headingRadians: 0, seconds: seconds)
            try world.step(seconds: seconds)
        }
        XCTAssertEqual(try world.characterState(of: character).groundState, .onGround)

        for frame in 0..<30 {
            let x = Float(frame + 1) / 60
            try world.moveKinematic(platform, to: [x, -0.25, 0], seconds: seconds)
            try world.moveCharacter(character, horizontalVelocity: .zero, headingRadians: 0, seconds: seconds)
            try world.step(seconds: seconds)
        }
        let moving = try world.characterState(of: character)

        try world.moveKinematic(platform, to: [0.5, -0.25, 0], seconds: seconds)
        try world.moveCharacter(character, horizontalVelocity: .zero, headingRadians: 0, seconds: seconds)
        try world.step(seconds: seconds)
        let stopped = try world.characterState(of: character)
        XCTAssertEqual(stopped.transform.position.x, moving.transform.position.x, accuracy: 0.005)

        try world.moveKinematic(platform, to: [0.5 - seconds, -0.25, 0], seconds: seconds)
        try world.moveCharacter(character, horizontalVelocity: .zero, headingRadians: 0, seconds: seconds)
        try world.step(seconds: seconds)
        let reversed = try world.characterState(of: character)
        XCTAssertLessThan(reversed.transform.position.x, stopped.transform.position.x - 0.005)

        let startY = try world.characterState(of: character).transform.position.y
        for frame in 0..<30 {
            let y = -0.25 + Float(frame + 1) / 60
            try world.moveKinematic(platform, to: [0.5 - seconds, y, 0], seconds: seconds)
            try world.moveCharacter(character, horizontalVelocity: .zero, headingRadians: 0, seconds: seconds)
            try world.step(seconds: seconds)
        }
        let lifted = try world.characterState(of: character)
        XCTAssertGreaterThan(lifted.transform.position.y, startY + 0.3)
        XCTAssertEqual(lifted.groundState, .onGround)
    }

    func testCapsuleCharacterCarriesMovingSupportVelocityIntoJump() throws {
        let world = try PhysicsWorld(maxBodies: 2)
        let platform = try world.createBox(position: [0, -0.25, 0], halfExtent: [3, 0.25, 3],
                                           motion: .kinematic)
        let character = try world.createCapsuleCharacter(feet: [0, 0.02, 0], radius: 0.35,
                                                         cylinderHalfHeight: 0.55)
        let seconds: Float = 1 / 60

        for frame in 0..<30 {
            try world.moveKinematic(platform, to: [Float(frame + 1) * seconds, -0.25, 0],
                                    seconds: seconds)
            try world.moveCharacter(character, horizontalVelocity: .zero, headingRadians: 0,
                                    seconds: seconds)
            try world.step(seconds: seconds)
        }

        let supported = try world.characterState(of: character)
        XCTAssertEqual(supported.groundState, .onGround)
        XCTAssertEqual(supported.velocity.x, 1, accuracy: 0.1)

        try world.moveKinematic(platform, to: [0.5 + seconds, -0.25, 0], seconds: seconds)
        try world.moveCharacter(character, horizontalVelocity: .zero, headingRadians: 0,
                                jumpSpeed: 4, seconds: seconds)
        try world.step(seconds: seconds)

        let launched = try world.characterState(of: character)
        XCTAssertEqual(launched.groundState, .inAir)
        XCTAssertGreaterThan(launched.transform.position.x, supported.transform.position.x)
        XCTAssertEqual(launched.velocity.x, 1, accuracy: 0.1)
        XCTAssertGreaterThan(launched.velocity.y, 3.5)
    }

    func testCapsuleCharacterDoesNotJumpFromSteepGround() throws {
        let world = try PhysicsWorld(maxBodies: 2)
        let angle = Float(55.0 * .pi / 180.0)
        _ = try world.createBox(position: [0, 0, 0], halfExtent: [5, 0.2, 5], motion: .stationary,
                                rotation: [0, 0, sin(angle / 2), cos(angle / 2)])
        let character = try world.createCapsuleCharacter(feet: [0, 0.2, 0], radius: 0.35,
                                                         cylinderHalfHeight: 0.55, maxSlopeDegrees: 45)
        for _ in 0..<4 {
            try world.moveCharacter(character, horizontalVelocity: .zero, headingRadians: 0, seconds: 1 / 60)
            try world.step(seconds: 1 / 60)
        }
        let beforeJump = try world.characterState(of: character)
        XCTAssertEqual(beforeJump.groundState, .onSteepGround)
        try world.moveCharacter(character, horizontalVelocity: .zero, headingRadians: 0,
                                jumpSpeed: 4, seconds: 1 / 60)
        try world.step(seconds: 1 / 60)
        let afterJumpRequest = try world.characterState(of: character)
        XCTAssertLessThan(afterJumpRequest.velocity.y, 1)

        for _ in 0..<30 {
            try world.moveCharacter(character, horizontalVelocity: [2, 0, 0], headingRadians: .pi / 2,
                                    seconds: 1 / 60)
            try world.step(seconds: 1 / 60)
        }
        let afterUphillAttempt = try world.characterState(of: character)
        XCTAssertLessThanOrEqual(afterUphillAttempt.transform.position.x,
                                  beforeJump.transform.position.x + 0.1)
        XCTAssertNotEqual(afterUphillAttempt.groundState, .onGround)
    }

    func testCapsuleCharacterWalksWalkableSlopeAndReportsGroundNormal() throws {
        let world = try PhysicsWorld(maxBodies: 2)
        let angle = Float(20.0 * .pi / 180.0)
        _ = try world.createBox(position: .zero, halfExtent: [2, 0.2, 2], motion: .stationary,
                                rotation: [0, 0, sin(angle / 2), cos(angle / 2)])

        let startX: Float = -1.25
        let startY = tan(angle) * startX + 0.2 / cos(angle) + 0.02
        let character = try world.createCapsuleCharacter(feet: [startX, startY, 0], radius: 0.35,
                                                         cylinderHalfHeight: 0.55, maxSlopeDegrees: 45)
        for _ in 0..<120 {
            try world.moveCharacter(character, horizontalVelocity: [1, 0, 0], headingRadians: .pi / 2,
                                    seconds: 1 / 60)
            try world.step(seconds: 1 / 60)
        }

        let state = try world.characterState(of: character)
        XCTAssertGreaterThan(state.transform.position.x, startX + 1.4)
        XCTAssertGreaterThan(state.transform.position.y, startY + 0.35)
        XCTAssertEqual(state.groundState, .onGround)
        XCTAssertEqual(state.groundNormal.x, -sin(angle), accuracy: 0.12)
        XCTAssertEqual(state.groundNormal.y, cos(angle), accuracy: 0.12)
    }

    func testCapsuleCharacterLandsAfterLongFall() throws {
        let world = try PhysicsWorld(maxBodies: 2)
        _ = try world.createBox(position: [0, -0.5, 0], halfExtent: [20, 0.5, 20], motion: .stationary)
        let character = try world.createCapsuleCharacter(feet: [0, 5_000, 0], radius: 0.35,
                                                         cylinderHalfHeight: 0.55)
        var state = try world.characterState(of: character)
        for _ in 0..<1_000 where state.groundState != .onGround {
            try world.moveCharacter(character, horizontalVelocity: .zero, headingRadians: 0, seconds: 0.05)
            try world.step(seconds: 0.05)
            state = try world.characterState(of: character)
        }
        XCTAssertEqual(state.groundState, .onGround)
        XCTAssertEqual(state.transform.position.y, 0, accuracy: 0.05)
    }

    func testSaturatedCharacterRosterReusesSlotsWithoutStaleColliders() throws {
        let world = try PhysicsWorld(maxBodies: 1, gravity: .zero)
        func spawn(_ slot: Int) throws -> PhysicsCharacter {
            try world.createCapsuleCharacter(feet: [Float(slot) * 3, 0, 0], radius: 0.35,
                                             cylinderHalfHeight: 0.55)
        }
        var roster = try (0..<PhysicsWorld.maximumCharacters).map(spawn)
        for round in 0..<(roster.count * 4) {
            let slot = round % roster.count
            let stale = roster[slot]
            let before = try world.characterState(of: stale)
            XCTAssertThrowsError(try spawn(slot)) {
                XCTAssertEqual($0 as? PhysicsError, .capacityReached)
            }
            XCTAssertEqual(try world.characterState(of: stale), before)
            try world.removeCharacter(stale)
            roster[slot] = try spawn(slot)
            XCTAssertThrowsError(try world.removeCharacter(stale)) {
                XCTAssertEqual($0 as? PhysicsError, .invalidCharacter)
            }
            try world.moveCharacter(roster[slot], horizontalVelocity: [1, 0, 0],
                                    headingRadians: 0, seconds: 1 / 60)
            try world.step(seconds: 1 / 60)
            for (index, handle) in roster.enumerated() {
                let point = try world.characterState(of: handle).transform.position
                XCTAssertEqual(point.x, Float(index) * 3 + (round >= index ? 1 / 60 : 0), accuracy: 0.0001)
                XCTAssertEqual(point.z, 0, accuracy: 0.0001)
            }
        }
        let walker = roster[0], blocker = roster[1]
        try world.moveCharacter(blocker, horizontalVelocity: .zero, headingRadians: 0, seconds: 1 / 60)
        let blockedX = try world.characterState(of: blocker).transform.position.x
        func advance(_ ticks: Int) throws -> Float {
            for _ in 0..<ticks {
                try world.moveCharacter(walker, horizontalVelocity: [3, 0, 0], headingRadians: 0, seconds: 1 / 60)
                try world.step(seconds: 1 / 60)
            }
            return try world.characterState(of: walker).transform.position.x
        }
        XCTAssertEqual(try advance(72), blockedX - 0.7, accuracy: 0.08)
        try world.removeCharacter(blocker)
        XCTAssertGreaterThan(try advance(30), blockedX + 0.5)
        for handle in roster where handle != blocker { try world.removeCharacter(handle) }
        let copy = try world.clone().world
        _ = try copy.createCapsuleCharacter(feet: .zero, radius: 0.35, cylinderHalfHeight: 0.55)
    }

    func testCharacterBoundsOwnershipRemovalAndCloneContract() throws {
        let world = try PhysicsWorld(maxBodies: 2)
        XCTAssertThrowsError(try world.createBox(position: .zero, halfExtent: [0.5, 0.5, 0.5],
                                                 motion: .stationary, rotation: [0, 0, 0, 0])) { error in
            XCTAssertEqual(error as? PhysicsError, .invalidInput)
        }
        let character = try world.createCapsuleCharacter(feet: .zero, radius: 0.35, cylinderHalfHeight: 0.55)
        let otherWorld = try PhysicsWorld(maxBodies: 2)
        XCTAssertThrowsError(try otherWorld.characterState(of: character)) { error in
            XCTAssertEqual(error as? PhysicsError, .invalidCharacter)
        }
        XCTAssertThrowsError(try world.clone()) { error in
            XCTAssertEqual(error as? PhysicsError, .charactersCannotBeCloned)
        }
        XCTAssertThrowsError(try world.moveCharacter(character, horizontalVelocity: [0, 1, 0],
                                                      headingRadians: 0, seconds: 1 / 60))
        XCTAssertThrowsError(try world.createCapsuleCharacter(feet: .zero, radius: .nan,
                                                              cylinderHalfHeight: 0.55))
        for _ in 1..<PhysicsWorld.maximumCharacters {
            _ = try world.createCapsuleCharacter(feet: .zero, radius: 0.35, cylinderHalfHeight: 0.55)
        }
        XCTAssertThrowsError(try world.createCapsuleCharacter(feet: .zero, radius: 0.35,
                                                              cylinderHalfHeight: 0.55)) { error in
            XCTAssertEqual(error as? PhysicsError, .capacityReached)
        }
        try world.removeCharacter(character)
        XCTAssertThrowsError(try world.characterState(of: character)) { error in
            XCTAssertEqual(error as? PhysicsError, .invalidCharacter)
        }
    }

    func testCharacterStateRemainsReadablePastInitialPositionBoundary() throws {
        let world = try PhysicsWorld(maxBodies: 1, gravity: .zero)
        let positive = try world.createCapsuleCharacter(feet: [100_000, 0, 0], radius: 0.35,
                                                        cylinderHalfHeight: 0.55)
        let negative = try world.createCapsuleCharacter(feet: [-100_000, 0, 0], radius: 0.35,
                                                        cylinderHalfHeight: 0.55)

        try world.moveCharacter(positive, horizontalVelocity: [1, 0, 0], headingRadians: 0, seconds: 0.05)
        try world.moveCharacter(negative, horizontalVelocity: [-1, 0, 0], headingRadians: 0, seconds: 0.05)

        XCTAssertGreaterThan(try world.characterState(of: positive).transform.position.x, 100_000)
        XCTAssertLessThan(try world.characterState(of: negative).transform.position.x, -100_000)
    }

    func testCharacterRejectsUnsupportedGravityAndStepHeight() throws {
        let sidewaysGravity = try PhysicsWorld(maxBodies: 1, gravity: [1, -9.81, 0])
        XCTAssertThrowsError(try sidewaysGravity.createCapsuleCharacter(
            feet: .zero, radius: 0.35, cylinderHalfHeight: 0.55))
        let upwardGravity = try PhysicsWorld(maxBodies: 1, gravity: [0, 9.81, 0])
        XCTAssertThrowsError(try upwardGravity.createCapsuleCharacter(
            feet: .zero, radius: 0.35, cylinderHalfHeight: 0.55))
        let world = try PhysicsWorld(maxBodies: 1)
        XCTAssertThrowsError(try world.createCapsuleCharacter(
            feet: .zero, radius: 0.35, cylinderHalfHeight: 0.55, stepHeight: 0.81))
        let foreignWorld = try PhysicsWorld(maxBodies: 1)
        let foreignCharacter = try foreignWorld.createCapsuleCharacter(
            feet: .zero, radius: 0.35, cylinderHalfHeight: 0.55)
        XCTAssertThrowsError(try world.moveCharacter(foreignCharacter, horizontalVelocity: .zero,
                                                      headingRadians: 0, seconds: 1 / 60)) { error in
            XCTAssertEqual(error as? PhysicsError, .invalidCharacter)
        }
    }

    func testBoxFallsRestsAndMovesWithImpulse() throws {
        let world = try PhysicsWorld(maxBodies: 4)
        _ = try world.createBox(position: [0, -0.5, 0], halfExtent: [5, 0.5, 5], motion: .stationary)
        let box = try world.createBox(position: [0, 2, 0], halfExtent: [0.5, 0.5, 0.5], motion: .dynamic)
        for _ in 0..<240 { try world.step(seconds: 1 / 60) }
        let atRest = try world.transform(of: box).position
        XCTAssertEqual(atRest.y, 0.5, accuracy: 0.08)
        try world.applyImpulse([2, 0, 0], to: box)
        for _ in 0..<30 { try world.step(seconds: 1 / 60) }
        XCTAssertGreaterThan(try world.transform(of: box).position.x, atRest.x + 0.05)
    }

    func testClonePreservesContactStateAndHasIndependentHandles() throws {
        let world = try PhysicsWorld(maxBodies: 8)
        let floor = try world.createBox(position: [0, -0.5, 0], halfExtent: [5, 0.5, 5], motion: .stationary)
        let box = try world.createBox(position: [0, 0.5, 0], halfExtent: [0.5, 0.5, 0.5], motion: .dynamic)
        for _ in 0..<90 { try world.step(seconds: 1 / 60) }
        let (copy, remap) = try world.clone()
        let cloneBox = try XCTUnwrap(remap[box])
        XCTAssertNotNil(remap[floor])
        XCTAssertThrowsError(try copy.transform(of: box))
        for _ in 0..<120 {
            try world.step(seconds: 1 / 60)
            try copy.step(seconds: 1 / 60)
            let left = try world.transform(of: box)
            let right = try copy.transform(of: cloneBox)
            XCTAssertEqual(left.position.x, right.position.x, accuracy: 0.0001)
            XCTAssertEqual(left.position.y, right.position.y, accuracy: 0.0001)
            XCTAssertEqual(left.position.z, right.position.z, accuracy: 0.0001)
        }
        try copy.applyImpulse([2, 0, 0], to: cloneBox)
        for _ in 0..<60 { try copy.step(seconds: 1 / 60) }
        XCTAssertGreaterThan(try copy.transform(of: cloneBox).position.x, 0.05)
        XCTAssertEqual(try world.transform(of: box).position.x, 0, accuracy: 0.01)
    }

    func testKinematicMotionPushesDynamicBox() throws {
        let world = try PhysicsWorld(maxBodies: 4, gravity: .zero)
        let proxy = try world.createBox(position: [-2, 0, 0], halfExtent: [0.5, 0.5, 0.5], motion: .kinematic)
        let box = try world.createBox(position: [0, 0, 0], halfExtent: [0.5, 0.5, 0.5], motion: .dynamic)
        XCTAssertThrowsError(try world.moveKinematic(box, to: [1, 0, 0], seconds: 1 / 60))
        XCTAssertThrowsError(try world.moveKinematic(proxy, to: [100, 0, 0], seconds: 1 / 60))
        for i in 1...90 {
            try world.moveKinematic(proxy, to: [-2 + Float(i) / 60, 0, 0], seconds: 1 / 60)
            try world.step(seconds: 1 / 60)
        }
        XCTAssertGreaterThan(try world.transform(of: box).position.x, 0.1)
    }

    func testSweepStopsAtDynamicBoxAndIgnoresOwnProxy() throws {
        let world = try PhysicsWorld(maxBodies: 4, gravity: .zero)
        let proxy = try world.createBox(position: [-2, 0, 0], halfExtent: [0.5, 0.5, 0.5], motion: .kinematic)
        let box = try world.createBox(position: [0, 0, 0], halfExtent: [0.5, 0.5, 0.5], motion: .dynamic)
        let hit = try XCTUnwrap(world.castDynamic(proxy, displacement: [2, 0, 0]))
        XCTAssertEqual(hit.body, box)
        XCTAssertEqual(hit.fraction, 0.5, accuracy: 0.03)
        XCTAssertLessThan(hit.normal.x, -0.9)
        XCTAssertNil(try world.castDynamic(proxy, displacement: [-1, 0, 0]))
        XCTAssertThrowsError(try world.castDynamic(box, displacement: [1, 0, 0]))
        XCTAssertThrowsError(try world.applyImpulse([100_000, 0, 0], to: box))
    }

    func testCloneAfterBodyRemovalAndNativeIdReuse() throws {
        let world = try PhysicsWorld(maxBodies: 4, gravity: .zero)
        let removed = try world.createBox(position: [0, 0, 0], halfExtent: [0.5, 0.5, 0.5], motion: .dynamic)
        let kept = try world.createBox(position: [3, 0, 0], halfExtent: [0.5, 0.5, 0.5], motion: .dynamic)
        try world.remove(removed)
        let replacement = try world.createBox(position: [6, 0, 0], halfExtent: [0.5, 0.5, 0.5], motion: .dynamic)
        let (copy, remap) = try world.clone()
        XCTAssertNil(remap[removed])
        XCTAssertEqual(try copy.transform(of: XCTUnwrap(remap[kept])).position.x, 3, accuracy: 0.001)
        XCTAssertEqual(try copy.transform(of: XCTUnwrap(remap[replacement])).position.x, 6, accuracy: 0.001)
        XCTAssertThrowsError(try world.remove(removed))
    }

    func testSphereSweepUsesCurvedSurface() throws {
        let world = try PhysicsWorld(maxBodies: 2, gravity: .zero)
        let proxy = try world.createSphere(position: [-2, 0.8, 0], radius: 0.5, motion: .kinematic)
        let target = try world.createSphere(position: .zero, radius: 0.5, motion: .dynamic)
        let hit = try XCTUnwrap(world.castDynamic(proxy, displacement: [2, 0, 0]))
        XCTAssertEqual(hit.body, target)
        XCTAssertEqual(hit.fraction, 0.7, accuracy: 0.03)
    }

    func testSphereFastContactAndClone() throws {
        let world = try PhysicsWorld(maxBodies: 2, gravity: .zero)
        _ = try world.createBox(position: .zero, halfExtent: [0.05, 5, 5], motion: .stationary)
        let sphere = try world.createSphere(position: [-2, 0, 0], radius: 0.1, motion: .dynamic)
        try world.applyImpulse([100, 0, 0], to: sphere)
        let (copy, mapping) = try world.clone()
        try world.step(seconds: 0.05)
        try copy.step(seconds: 0.05)
        XCTAssertLessThan(try world.transform(of: sphere).position.x, 0)
        XCTAssertLessThan(try copy.transform(of: XCTUnwrap(mapping[sphere])).position.x, 0)
    }

    func testSphereRejectsInvalidRadius() throws {
        let world = try PhysicsWorld(maxBodies: 1)
        for radius: Float in [0, 0.049, 1001, .nan, .infinity] {
            XCTAssertThrowsError(try world.createSphere(position: .zero, radius: radius, motion: .dynamic))
        }
        _ = try world.createSphere(position: .zero, radius: 0.05, motion: .dynamic)
    }

    func testLinearCastPreventsFastBoxTunneling() throws {
        let world = try PhysicsWorld(maxBodies: 2, gravity: .zero)
        _ = try world.createBox(position: [0, 0, 0], halfExtent: [0.05, 5, 5], motion: .stationary)
        let box = try world.createBox(position: [-2, 0, 0], halfExtent: [0.1, 0.1, 0.1], motion: .dynamic)
        try world.applyImpulse([100, 0, 0], to: box)
        try world.step(seconds: 0.05)
        XCTAssertLessThan(try world.transform(of: box).position.x, 0)
    }

    func testSurfaceRestitutionAndClonedFastContact() throws {
        func makeWorld(restitution: Float) throws -> (PhysicsWorld, PhysicsBody, PhysicsBody) {
            let world = try PhysicsWorld(maxBodies: 2, gravity: .zero)
            let wall = try world.createBox(position: .zero, halfExtent: [0.05, 5, 5], motion: .stationary,
                                           surface: PhysicsSurface(friction: 0, restitution: restitution))
            let box = try world.createBox(position: [-2, 0, 0], halfExtent: [0.1, 0.1, 0.1], motion: .dynamic,
                                          surface: PhysicsSurface(friction: 0, restitution: 0))
            return (world, wall, box)
        }
        let (elastic, wall, box) = try makeWorld(restitution: 1)
        let (copy, remap) = try elastic.clone()
        let copiedBox = try XCTUnwrap(remap[box])
        let (inelastic, _, inelasticBox) = try makeWorld(restitution: 0)
        for (world, body) in [(elastic, box), (copy, copiedBox), (inelastic, inelasticBox)] {
            try world.applyImpulse([100, 0, 0], to: body)
            try world.step(seconds: 0.05)
            for _ in 0..<4 { try world.step(seconds: 0.05) }
        }
        let bounce = try elastic.transform(of: box).position.x
        XCTAssertLessThan(bounce, -1)
        XCTAssertEqual(try copy.transform(of: copiedBox).position.x, bounce, accuracy: 0.001)
        XCTAssertGreaterThan(try inelastic.transform(of: inelasticBox).position.x, bounce + 0.5)

        // Retiring the wall removes its physical contact from the cloned world as well.
        let copiedWall = try XCTUnwrap(remap[wall])
        try copy.remove(copiedWall)
        XCTAssertThrowsError(try copy.transform(of: copiedWall))
        try copy.applyImpulse([200, 0, 0], to: copiedBox)
        for _ in 0..<5 { try copy.step(seconds: 0.05) }
        XCTAssertGreaterThan(try copy.transform(of: copiedBox).position.x, 0)
    }

    func testSurfaceFrictionChangesSlidingDistance() throws {
        func slide(friction: Float) throws -> (Float, Float) {
            let world = try PhysicsWorld(maxBodies: 2)
            let surface = PhysicsSurface(friction: friction)
            _ = try world.createBox(position: [0, -0.5, 0], halfExtent: [20, 0.5, 20],
                                    motion: .stationary, surface: surface)
            let box = try world.createBox(position: [0, 0.5, 0], halfExtent: [0.5, 0.5, 0.5],
                                          motion: .dynamic, surface: surface)
            for _ in 0..<30 { try world.step(seconds: 1 / 60) }
            let (copy, remap) = try world.clone()
            let copiedBox = try XCTUnwrap(remap[box])
            try world.applyImpulse([3, 0, 0], to: box)
            try copy.applyImpulse([3, 0, 0], to: copiedBox)
            for _ in 0..<60 { try world.step(seconds: 1 / 60); try copy.step(seconds: 1 / 60) }
            return try (world.transform(of: box).position.x, copy.transform(of: copiedBox).position.x)
        }
        let low = try slide(friction: 0)
        let high = try slide(friction: 1)
        XCTAssertEqual(low.0, low.1, accuracy: 0.001)
        XCTAssertEqual(high.0, high.1, accuracy: 0.001)
        XCTAssertGreaterThan(low.0, high.0 + 0.5)
    }

    func testInvalidSurfaceDoesNotConsumeBodyCapacity() throws {
        let world = try PhysicsWorld(maxBodies: 1, gravity: .zero)
        for surface in [PhysicsSurface(friction: -.ulpOfOne), PhysicsSurface(friction: 1.01),
                        PhysicsSurface(friction: .nan), PhysicsSurface(restitution: -.ulpOfOne),
                        PhysicsSurface(restitution: 1.01), PhysicsSurface(restitution: .infinity)] {
            XCTAssertThrowsError(try world.createBox(position: .zero, halfExtent: [0.5, 0.5, 0.5],
                                                     motion: .dynamic, surface: surface)) { error in
                XCTAssertEqual(error as? PhysicsError, .invalidInput)
            }
        }
        _ = try world.createBox(position: .zero, halfExtent: [0.5, 0.5, 0.5], motion: .dynamic,
                                surface: PhysicsSurface(friction: 1, restitution: 1))
    }

    func testDenseWorldCloneAndStepStaysStable() throws {
        let world = try PhysicsWorld(maxBodies: 256)
        _ = try world.createBox(position: [0, -0.5, 0], halfExtent: [20, 0.5, 20], motion: .stationary)
        var boxes: [PhysicsBody] = []
        for index in 0..<255 {
            boxes.append(try world.createBox(
                position: [Float(index % 17) * 1.03 - 8, 0.5, Float(index / 17) * 1.03 - 7],
                halfExtent: [0.5, 0.5, 0.5], motion: .dynamic))
        }
        for _ in 0..<10 { try world.step(seconds: 1 / 60) }
        let start = ProcessInfo.processInfo.systemUptime
        let (copy, remap) = try world.clone()
        for _ in 0..<30 { try world.step(seconds: 1 / 60); try copy.step(seconds: 1 / 60) }
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        for body in boxes {
            let a = try world.transform(of: body).position
            let b = try copy.transform(of: XCTUnwrap(remap[body])).position
            XCTAssertEqual(a.x, b.x, accuracy: 0.001)
            XCTAssertEqual(a.y, b.y, accuracy: 0.001)
            XCTAssertEqual(a.z, b.z, accuracy: 0.001)
        }
        print("Jolt 255-box clone and 60 steps wall time: \(elapsed)s")
    }

    func testQueryOnlyProxyDetectsBoxWithoutSolverForce() throws {
        let world = try PhysicsWorld(maxBodies: 3, gravity: .zero)
        let proxy = try world.createBox(position: [-2, 0, 0], halfExtent: [0.5, 0.5, 0.5], motion: .queryOnly)
        let box = try world.createBox(position: [0, 0, 0], halfExtent: [0.5, 0.5, 0.5], motion: .dynamic)
        let hit = try XCTUnwrap(world.castDynamic(proxy, displacement: [2, 0, 0]))
        XCTAssertEqual(hit.body, box)
        for i in 1...90 {
            try world.moveKinematic(proxy, to: [-2 + Float(i) / 60, 0, 0], seconds: 1 / 60)
            try world.step(seconds: 1 / 60)
        }
        XCTAssertEqual(try world.transform(of: box).position.x, 0, accuracy: 0.001)
        try world.applyImpulse([1, 0, 0], to: box)
        for _ in 0..<20 { try world.step(seconds: 1 / 60) }
        XCTAssertGreaterThan(try world.transform(of: box).position.x, 0.1)
        let (copy, remap) = try world.clone()
        let copiedProxy = try XCTUnwrap(remap[proxy])
        try copy.moveKinematic(copiedProxy, to: [-0.4, 0, 0], seconds: 1 / 60)
        try copy.step(seconds: 1 / 60)
    }

    func testQueryOnlyPushCannotDriveBoxThroughThinWall() throws {
        let world = try PhysicsWorld(maxBodies: 3, gravity: .zero)
        let proxy = try world.createBox(position: [-1.1, 0, 0], halfExtent: [0.5, 0.5, 0.5], motion: .queryOnly)
        let box = try world.createBox(position: [0, 0, 0], halfExtent: [0.5, 0.5, 0.5], motion: .dynamic)
        _ = try world.createBox(position: [0.65, 0, 0], halfExtent: [0.05, 2, 2], motion: .stationary)
        for _ in 0..<240 {
            try world.applyImpulse([0.03, 0, 0], to: box)
            try world.moveKinematic(proxy, to: [-0.95, 0, 0], seconds: 1 / 60)
            try world.step(seconds: 1 / 60)
        }
        XCTAssertLessThan(try world.transform(of: box).position.x, 0.2)
    }

    func testQueryOverlapReportsOutwardNormalAndDepth() throws {
        let world = try PhysicsWorld(maxBodies: 3, gravity: .zero)
        let proxy = try world.createBox(position: [-0.8, 0, 0], halfExtent: [0.5, 0.5, 0.5], motion: .queryOnly)
        let crate = try world.createBox(position: [0, 0, 0], halfExtent: [0.5, 0.5, 0.5], motion: .dynamic)
        let overlap = try XCTUnwrap(world.overlapDynamic(proxy))
        XCTAssertEqual(overlap.body, crate)
        XCTAssertEqual(overlap.depth, 0.2, accuracy: 0.02)
        XCTAssertLessThan(overlap.normal.x, -0.99)
        XCTAssertThrowsError(try world.overlapDynamic(crate))
        try world.remove(crate)
        XCTAssertNil(try world.overlapDynamic(proxy))
    }

    func testBoundsAndBodyOwnership() throws {
        let a = try PhysicsWorld(maxBodies: 1)
        let b = try PhysicsWorld(maxBodies: 1)
        let box = try a.createBox(position: .zero, halfExtent: [0.5, 0.5, 0.5], motion: .dynamic)
        XCTAssertThrowsError(try b.transform(of: box))
        XCTAssertThrowsError(try a.createBox(position: .zero, halfExtent: [0.5, 0.5, 0.5], motion: .dynamic))
        XCTAssertThrowsError(try a.applyImpulse([.nan, 0, 0], to: box))
        XCTAssertThrowsError(try a.step(seconds: .infinity))
        try a.remove(box)
        XCTAssertThrowsError(try a.transform(of: box))
        _ = try a.createBox(position: .zero, halfExtent: [0.5, 0.5, 0.5], motion: .stationary)
    }
}
