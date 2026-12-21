import AegisPhysics
import XCTest

final class CharacterTraversalTests: XCTestCase {
    func testCombinedTickDeliversContactsOnceAcrossInvalidInputAndRetry() throws {
        let world = try PhysicsWorld(maxBodies: 2)
        try world.enableContactEvents()
        _ = try world.createBox(position: [0, -0.5, 0], halfExtent: [2, 0.5, 2], motion: .stationary)
        _ = try world.createSphere(position: [0, 0.49, 0], radius: 0.5, motion: .dynamic)
        let actor = try world.createCapsuleCharacter(feet: [1, 0, 0], radius: 0.3, cylinderHalfHeight: 0.5)
        func advance(_ seconds: Float, jump: Float = 0) throws {
            try world.step(seconds: seconds, moving: actor, horizontalVelocity: .zero,
                           headingRadians: 0, jumpSpeed: jump)
        }
        try advance(1 / 60)
        let grounded = try world.characterState(of: actor)
        XCTAssertEqual(grounded.groundState, .onGround)
        XCTAssertThrowsError(try advance(.nan)) { XCTAssertEqual($0 as? PhysicsError, .invalidInput) }
        XCTAssertThrowsError(try advance(1 / 60, jump: -1)) { XCTAssertEqual($0 as? PhysicsError, .invalidInput) }
        XCTAssertEqual(try world.characterState(of: actor), grounded)
        try advance(1 / 60, jump: 4)
        XCTAssertEqual(try world.characterState(of: actor).groundState, .inAir)
        let batch = try world.drainContactEvents()
        XCTAssertEqual(batch.discardedCount, 0)
        XCTAssertEqual(batch.events.map(\.step), [1, 2])
        XCTAssertEqual(batch.events.map(\.phase), [.began, .persisted])
    }

    func testCombinedTickRefusesBeforePushAndFinishesAcrossWatermark() throws {
        let grant = max(PhysicsWorld.characterMoveScratchBoundBytes, PhysicsWorld.rigidStepScratchBoundBytes)
        XCTAssertEqual(grant, PhysicsWorld.characterStepScratchBoundBytes)
        let center: SIMD3<Float> = [0.56, 0.8, 0]
        func run(combined: Bool) throws -> (PhysicsCharacterState, PhysicsTransform, SIMD3<Float>) {
            let world = try PhysicsWorld(maxBodies: 1, gravity: .zero)
            let box = try world.createBox(position: center, halfExtent: [0.25, 0.8, 1], motion: .dynamic)
            let actor = try world.createCapsuleCharacter(feet: .zero, radius: 0.3, cylinderHalfHeight: 0.5)
            func tick(_ bytes: Int) throws {
                try world.step(seconds: 1 / 60, moving: actor, horizontalVelocity: [3, 0, 0],
                               headingRadians: 1, scratchBudgetBytes: bytes)
            }
            if combined {
                let initial = try world.characterState(of: actor)
                try world.setScratchWorkingLimit(bytes: 1)
                XCTAssertThrowsError(try tick(grant - 1)) { XCTAssertEqual($0 as? PhysicsError, .capacityReached) }
                XCTAssertEqual(try world.characterState(of: actor), initial)
                XCTAssertEqual(try world.velocity(at: center, of: box), .zero)
                XCTAssertEqual(world.peakScratchBytes, 0)
                try tick(grant)
                XCTAssertTrue(world.needsScratchRecovery)
                let pushed = try world.characterState(of: actor)
                let body = try world.transform(of: box)
                XCTAssertGreaterThan(body.position.x, center.x)
                XCTAssertThrowsError(try tick(grant)) { XCTAssertEqual($0 as? PhysicsError, .capacityReached) }
                XCTAssertEqual(try world.characterState(of: actor), pushed)
                XCTAssertEqual(try world.transform(of: box), body)
                try world.setScratchWorkingLimit(bytes: world.peakScratchBytes)
                try tick(grant)
            } else {
                for _ in 0..<2 {
                    try world.moveCharacter(actor, horizontalVelocity: [3, 0, 0], headingRadians: 1, seconds: 1 / 60)
                    try world.step(seconds: 1 / 60)
                }
            }
            return (try world.characterState(of: actor), try world.transform(of: box),
                    try world.velocity(at: center, of: box))
        }
        let expected = try run(combined: false)
        let recovered = try run(combined: true)
        XCTAssertEqual(recovered.0, expected.0)
        XCTAssertEqual(recovered.1, expected.1)
        XCTAssertEqual(recovered.2, expected.2)
    }

    func testLocalContactLimitIncludesPeersAndRefusesBeforePush() throws {
        let limit = PhysicsWorld.maximumCharacterHits
        XCTAssertEqual(limit, 128)
        let world = try PhysicsWorld(maxBodies: limit + 2, gravity: .zero)
        for _ in 0..<limit {
            _ = try world.createBox(position: [0, -0.5, 0], halfExtent: [2, 0.5, 2], motion: .stationary)
        }
        _ = try world.createBox(position: [20, 0, 0], halfExtent: [1, 1, 1], motion: .stationary)
        let actor = try world.createCapsuleCharacter(feet: .zero, radius: 0.3, cylinderHalfHeight: 0.5)
        let initial = try world.characterState(of: actor)
        func move() throws {
            try world.moveCharacter(actor, horizontalVelocity: [3, 0, 0], headingRadians: 1, seconds: 1 / 60)
        }
        let center: SIMD3<Float> = [0.56, 0.8, 0]
        let box = try world.createBox(position: center, halfExtent: [0.25, 0.8, 1], motion: .dynamic)
        XCTAssertThrowsError(try move()) { XCTAssertEqual($0 as? PhysicsError, .capacityReached) }
        XCTAssertEqual(try world.velocity(at: center, of: box), .zero)
        try world.remove(box)
        let peer = try world.createCapsuleCharacter(feet: [0.5, 0, 0], radius: 0.3, cylinderHalfHeight: 0.5)
        XCTAssertThrowsError(try move()) { XCTAssertEqual($0 as? PhysicsError, .capacityReached) }
        XCTAssertEqual(try world.characterState(of: actor), initial)
        XCTAssertEqual(world.peakScratchBytes, 0)
        try world.removeCharacter(peer)
        try move()
        XCTAssertNotEqual(try world.characterState(of: actor).transform.rotation, initial.transform.rotation)
    }

    func testOverflowDuringMovementRequiresRebuild() throws {
        func traverse(walls: Int, combined: Bool = false) throws {
            let world = try PhysicsWorld(maxBodies: walls, gravity: .zero)
            for _ in 0..<walls {
                _ = try world.createBox(position: [1, 0, 0], halfExtent: [0.1, 2, 2], motion: .stationary)
            }
            let actor = try world.createCapsuleCharacter(feet: .zero, radius: 0.3, cylinderHalfHeight: 0.5)
            func move() throws {
                if combined {
                    try world.step(seconds: 0.05, moving: actor, horizontalVelocity: [20, 0, 2], headingRadians: 0)
                } else {
                    try world.moveCharacter(actor, horizontalVelocity: [20, 0, 2], headingRadians: 0, seconds: 0.05)
                }
            }
            if walls > PhysicsWorld.maximumCharacterHits {
                for operation in [move, { _ = try world.characterState(of: actor) },
                                  { try world.step(seconds: 1 / 60) }, { _ = try world.drainContactEvents() }, move] {
                    XCTAssertThrowsError(try operation()) { XCTAssertEqual($0 as? PhysicsError, .simulationFailed) }
                }
            } else {
                try move()
                let x = try world.characterState(of: actor).transform.position.x
                XCTAssertGreaterThan(x, 0.5)
                XCTAssertLessThan(x, 0.61)
            }
        }
        try traverse(walls: PhysicsWorld.maximumCharacterHits + 1)
        try traverse(walls: PhysicsWorld.maximumCharacterHits + 1, combined: true)
        try traverse(walls: PhysicsWorld.maximumCharacterHits)
    }

    func testScratchRefusalBeforeHeadingAndBodyImpulse() throws {
        let grant = PhysicsWorld.characterMoveScratchBoundBytes
        XCTAssertGreaterThan(grant, 0)
        XCTAssertLessThanOrEqual(grant, PhysicsWorld.scratchAllocatorCapacityBytesPerWorld)
        func push(refuse: Bool) throws -> (PhysicsCharacterState, SIMD3<Float>) {
            let world = try PhysicsWorld(maxBodies: 1, gravity: .zero)
            let center: SIMD3<Float> = [0.56, 0.8, 0]
            let box = try world.createBox(position: center, halfExtent: [0.25, 0.8, 1], motion: .dynamic)
            let actor = try world.createCapsuleCharacter(feet: .zero, radius: 0.3, cylinderHalfHeight: 0.5)
            func move(_ bytes: Int) throws {
                try world.moveCharacter(actor, horizontalVelocity: [3, 0, 0], headingRadians: 1,
                                        seconds: 1 / 60, scratchBudgetBytes: bytes)
            }
            let initial = try world.characterState(of: actor)
            if refuse {
                for bytes in [-1, 0, grant - 1] {
                    XCTAssertThrowsError(try move(bytes)) {
                        XCTAssertEqual($0 as? PhysicsError, bytes < 0 ? .invalidInput : .capacityReached)
                    }
                    XCTAssertEqual(try world.characterState(of: actor), initial)
                    XCTAssertEqual(try world.velocity(at: center, of: box), .zero)
                    XCTAssertEqual(world.peakScratchBytes, 0)
                    XCTAssertFalse(world.needsScratchRecovery)
                }
                try move(grant)
            } else {
                try world.moveCharacter(actor, horizontalVelocity: [3, 0, 0], headingRadians: 1, seconds: 1 / 60)
            }
            let state = try world.characterState(of: actor)
            let velocity = try world.velocity(at: center, of: box)
            XCTAssertNotEqual(state.transform.rotation, initial.transform.rotation)
            XCTAssertGreaterThan(velocity.x, 0)
            XCTAssertLessThanOrEqual(world.peakScratchBytes, grant)
            return (state, velocity)
        }
        let reference = try push(refuse: false)
        let recovered = try push(refuse: true)
        XCTAssertEqual(reference.0, recovered.0)
        XCTAssertEqual(reference.1, recovered.1)
    }

    func testGroundedJumpNeedsBothGrantAndRecoveredWatermark() throws {
        let world = try PhysicsWorld(maxBodies: 1)
        _ = try world.createBox(position: [0, -0.5, 0], halfExtent: [3, 0.5, 3], motion: .stationary)
        let actor = try world.createCapsuleCharacter(feet: .zero, radius: 0.3, cylinderHalfHeight: 0.5)
        try world.setScratchWorkingLimit(bytes: 1)
        try world.moveCharacter(actor, horizontalVelocity: .zero, headingRadians: 0, seconds: 1 / 60)
        let grounded = try world.characterState(of: actor)
        XCTAssertEqual(grounded.groundState, .onGround)
        XCTAssertTrue(world.needsScratchRecovery)
        let grant = PhysicsWorld.characterMoveScratchBoundBytes
        func jump(_ bytes: Int) throws {
            try world.moveCharacter(actor, horizontalVelocity: .zero, headingRadians: 0, jumpSpeed: 4,
                                    seconds: 1 / 60, scratchBudgetBytes: bytes)
        }
        XCTAssertThrowsError(try jump(grant)) { XCTAssertEqual($0 as? PhysicsError, .capacityReached) }
        try world.setScratchWorkingLimit(bytes: grant)
        XCTAssertThrowsError(try jump(grant - 1)) { XCTAssertEqual($0 as? PhysicsError, .capacityReached) }
        XCTAssertEqual(try world.characterState(of: actor), grounded)
        try jump(grant)
        let airborne = try world.characterState(of: actor)
        XCTAssertEqual(airborne.groundState, .inAir)
        XCTAssertGreaterThan(airborne.transform.position.y, grounded.transform.position.y + 0.03)
        XCTAssertLessThanOrEqual(world.peakScratchBytes, grant)
    }

    func testFloorSnapCanBeDisabledAndRejectsInvalidDistances() throws {
        func cross(_ snap: Float) throws -> PhysicsCharacterState {
            let world = try PhysicsWorld(maxBodies: 2)
            _ = try world.createBox(position: [0, -0.5, 0], halfExtent: [8, 0.5, 2], motion: .stationary)
            let platform = try world.createBox(position: [0, 0.1, 0], halfExtent: [1, 0.1, 1], motion: .stationary)
            let character = try world.createCapsuleCharacter(feet: [0, 0.22, 0], radius: 0.2,
                                                              cylinderHalfHeight: 0.55, stepHeight: 0.3)
            try world.setCharacterFloorSnap(snap, for: character)
            XCTAssertThrowsError(try world.setCharacterFloorSnap(.nan, for: character))
            XCTAssertThrowsError(try world.setCharacterFloorSnap(0.81, for: character))
            for _ in 0..<30 {
                try world.moveCharacter(character, horizontalVelocity: .zero, headingRadians: 0, seconds: 1 / 60)
                try world.step(seconds: 1 / 60)
            }
            try world.remove(platform)
            try world.moveCharacter(character, horizontalVelocity: .zero, headingRadians: 0, seconds: 1 / 60)
            try world.step(seconds: 1 / 60)
            return try world.characterState(of: character)
        }
        let snapped = try cross(0.3)
        let unsnapped = try cross(0)
        XCTAssertEqual(snapped.groundState, .onGround)
        XCTAssertEqual(snapped.transform.position.y, 0, accuracy: 0.05)
        XCTAssertGreaterThan(unsnapped.transform.position.y, snapped.transform.position.y + 0.03)
    }

    func testOversizedStepBlocksWhileLegalStepCanBeDescended() throws {
        let world = try PhysicsWorld(maxBodies: 4)
        _ = try world.createBox(position: [0, -0.5, 0], halfExtent: [8, 0.5, 2], motion: .stationary)
        _ = try world.createBox(position: [0.8, 0.1, 0], halfExtent: [0.4, 0.1, 1], motion: .stationary)
        _ = try world.createBox(position: [2.5, 0.45, 0], halfExtent: [0.3, 0.45, 1], motion: .stationary)
        let character = try world.createCapsuleCharacter(feet: [-0.5, 0.02, 0], radius: 0.35,
                                                          cylinderHalfHeight: 0.55, stepHeight: 0.3)
        var climbed = false
        var descended = false
        for _ in 0..<210 {
            try world.moveCharacter(character, horizontalVelocity: [1, 0, 0], headingRadians: 0, seconds: 1 / 60)
            try world.step(seconds: 1 / 60)
            let state = try world.characterState(of: character)
            if state.transform.position.y > 0.14 { climbed = true }
            if climbed && state.transform.position.x > 1.55 && state.transform.position.y < 0.08 {
                descended = true
            }
            XCTAssertGreaterThan(state.transform.position.y, -0.1)
        }
        let final = try world.characterState(of: character)
        XCTAssertTrue(climbed)
        XCTAssertTrue(descended)
        XCTAssertLessThan(final.transform.position.x, 2.2)
        XCTAssertEqual(final.groundState, .onGround)
    }

    func testSensorDoesNotSupportOrBlockCharacter() throws {
        let world = try PhysicsWorld(maxBodies: 3)
        _ = try world.createBox(position: [0, -0.5, 0], halfExtent: [4, 0.5, 2], motion: .stationary)
        _ = try world.createBox(position: [1, 0.7, 0], halfExtent: [0.2, 0.7, 1], motion: .queryOnly)
        let character = try world.createCapsuleCharacter(feet: [0, 0.02, 0], radius: 0.35,
                                                          cylinderHalfHeight: 0.55)
        for _ in 0..<100 {
            try world.moveCharacter(character, horizontalVelocity: [1, 0, 0], headingRadians: 0, seconds: 1 / 60)
            try world.step(seconds: 1 / 60)
        }
        let state = try world.characterState(of: character)
        XCTAssertGreaterThan(state.transform.position.x, 1.4)
        XCTAssertEqual(state.groundState, .onGround)
        XCTAssertEqual(state.transform.position.y, 0, accuracy: 0.05)
    }
}
