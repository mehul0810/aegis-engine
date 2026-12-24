import AegisPhysics
import XCTest

final class CharacterBatchTests: XCTestCase {
    private func actor(_ world: PhysicsWorld, x: Float) throws -> PhysicsCharacter {
        try world.createCapsuleCharacter(feet: [x, 0, 0], radius: 0.3, cylinderHalfHeight: 0.5)
    }

    private func input(_ actor: PhysicsCharacter, _ speed: Float) -> PhysicsCharacterInput {
        PhysicsCharacterInput(character: actor, horizontalVelocity: [speed, 0, 0], headingRadians: 1)
    }

    func testCombinedGrantsRefuseBeforeMovementAndRetryOnce() throws {
        let grant = PhysicsWorld.characterStepScratchBoundBytes
        for batch in [false, true] {
            func run(retrying: Bool) throws -> [PhysicsCharacterState] {
                let world = try PhysicsWorld(maxBodies: 2, scheduling: retrying
                    ? .adaptive(maxWorkers: 2, minimumActiveBodies: 1) : .serial)
                try world.enableContactEvents()
                _ = try world.createBox(position: [0, -0.5, 0], halfExtent: [5, 0.5, 5], motion: .stationary)
                let ball = try world.createSphere(position: [0, 0.49, 3], radius: 0.5, motion: .dynamic)
                let first = try actor(world, x: -1), second = try actor(world, x: 1)
                func states() throws -> [PhysicsCharacterState] {
                    try [world.characterState(of: first), world.characterState(of: second)]
                }
                func advance(_ limit: Int, _ bytes: Int) throws -> Int {
                    if batch {
                        return try world.step(seconds: 1 / 60, moving: [input(second, -1), input(first, 1)],
                                              sharedWorkerLimit: limit, scratchBudgetBytes: bytes)
                    }
                    return try world.step(seconds: 1 / 60, moving: first, horizontalVelocity: [1, 0, 0],
                                          headingRadians: 1, sharedWorkerLimit: limit, scratchBudgetBytes: bytes)
                }
                let initial = try states()
                let original = try world.transform(of: ball)
                if retrying {
                    for (limit, bytes, error) in [(-1, grant, PhysicsError.invalidInput),
                                                  (0, -1, .invalidInput), (2, grant - 1, .capacityReached)] {
                        XCTAssertThrowsError(try advance(limit, bytes)) { XCTAssertEqual($0 as? PhysicsError, error) }
                        XCTAssertEqual(try states(), initial)
                        XCTAssertEqual(try world.transform(of: ball), original)
                        XCTAssertEqual(world.peakScratchBytes, 0)
                        XCTAssertTrue(try world.drainContactEvents().events.isEmpty)
                    }
                }
                var result = [PhysicsCharacterState]()
                for (index, limit) in [0, Int.max, 0].enumerated() {
                    let admitted = try advance(limit, grant)
                    XCTAssertEqual(admitted, world.lastStepWorkerCount)
                    XCTAssertLessThanOrEqual(admitted, retrying ? min(limit, 2) : 0)
                    XCTAssertEqual(try world.drainContactEvents().events.map(\.step), [UInt64(index + 1)])
                    result += try states()
                }
                XCTAssertNotEqual(result[0], initial[0])
                return result
            }
            XCTAssertEqual(try run(retrying: true), try run(retrying: false))
        }
    }

    func testReversedInputsMatchCreationOrderAndSingleRigidStep() throws {
        func replay(batch: Bool) throws -> [PhysicsCharacterState] {
            let world = try PhysicsWorld(maxBodies: 2)
            try world.enableContactEvents()
            _ = try world.createBox(position: [0, -0.5, 0], halfExtent: [5, 0.5, 5], motion: .stationary)
            _ = try world.createSphere(position: [0, 0.49, 3], radius: 0.5, motion: .dynamic)
            let a = try actor(world, x: -0.5)
            let b = try actor(world, x: 0.5)
            var states = [PhysicsCharacterState]()
            for tick in 1...12 {
                let left = input(a, 3), right = input(b, -2)
                if batch {
                    try world.step(seconds: 1 / 60, moving: [right, left])
                } else {
                    for move in [left, right] {
                        try world.moveCharacter(move.character, horizontalVelocity: move.horizontalVelocity,
                                                headingRadians: move.headingRadians, seconds: 1 / 60)
                    }
                    try world.step(seconds: 1 / 60)
                }
                let contacts = try world.drainContactEvents()
                XCTAssertEqual(contacts.discardedCount, 0)
                XCTAssertEqual(contacts.events.map(\.step), [UInt64(tick)])
                let first = try world.characterState(of: a), second = try world.characterState(of: b)
                states += [first, second]
                let separation = second.transform.position.x - first.transform.position.x
                XCTAssertGreaterThanOrEqual(separation, 0.59)
                if tick == 12 { XCTAssertLessThan(separation, 0.7) }
            }
            return states
        }
        XCTAssertEqual(try replay(batch: true), try replay(batch: false))
    }

    func testLaterRefusalPrecedesEarlierPushAndScratchUse() throws {
        let world = try PhysicsWorld(maxBodies: 130, gravity: .zero)
        let center: SIMD3<Float> = [0.56, 0.8, 0]
        let box = try world.createBox(position: center, halfExtent: [0.25, 0.8, 1], motion: .dynamic)
        let floors = try (0...PhysicsWorld.maximumCharacterHits).map { _ in
            try world.createBox(position: [10, -0.5, 0], halfExtent: [2, 0.5, 2], motion: .stationary)
        }
        let first = try actor(world, x: 0)
        let second = try actor(world, x: 10)
        let before = try world.characterState(of: first)
        let moves = [input(first, 3), input(second, 3)]
        XCTAssertThrowsError(try world.step(seconds: 1 / 60, moving: moves)) {
            XCTAssertEqual($0 as? PhysicsError, .capacityReached)
        }
        XCTAssertEqual(try world.characterState(of: first), before)
        XCTAssertEqual(try world.velocity(at: center, of: box), .zero)
        XCTAssertEqual(world.peakScratchBytes, 0)
        try world.remove(floors[0])
        try world.step(seconds: 1 / 60, moving: moves)
        XCTAssertGreaterThan(try world.transform(of: box).position.x, center.x)
        XCTAssertGreaterThan(try world.characterState(of: second).transform.position.x, 10)
    }

    func testExcessSupportVelocityBeforeFirstMoveMatchesSingleCharacterFailure() throws {
        let world = try PhysicsWorld(maxBodies: 1, gravity: .zero)
        let platform = try world.createBox(position: [0, -0.5, 0], halfExtent: [3, 0.5, 3],
                                           motion: .dynamic, mass: 1)
        let first = try actor(world, x: 0)
        try world.moveCharacter(first, horizontalVelocity: .zero, headingRadians: 0, seconds: 0.01)
        let before = try world.characterState(of: first)
        XCTAssertEqual(before.groundState, .onGround)
        try world.applyImpulse([150, 0, 0], to: platform)
        // The request is valid. With support velocity it exceeds 200 m/s.
        XCTAssertThrowsError(try world.step(seconds: 0.01, moving: [input(first, 60)])) {
            XCTAssertEqual($0 as? PhysicsError, .simulationFailed)
        }
        XCTAssertEqual(try world.characterState(of: first), before)
        XCTAssertEqual(try world.transform(of: platform).position.x, 0)
        try world.applyImpulse([-150, 0, 0], to: platform)
        try world.step(seconds: 0.01, moving: [input(first, 1)])
        XCTAssertGreaterThan(try world.characterState(of: first).transform.position.x, 0)
    }

    func testNewPeerAfterFirstMoveMakesOverflowTerminal() throws {
        let world = try PhysicsWorld(maxBodies: PhysicsWorld.maximumCharacterHits, gravity: .zero)
        for _ in 0..<PhysicsWorld.maximumCharacterHits {
            _ = try world.createBox(position: [0, -0.5, 0], halfExtent: [0.15, 0.5, 1], motion: .stationary)
        }
        let first = try actor(world, x: -1.4)
        let second = try actor(world, x: 0)
        // Both pass at the start. The first ends 0.65 m from the second,
        // inside its predictive query, adding a peer to 128 floor hits.
        let moves = [input(second, 0), input(first, 15)]
        XCTAssertThrowsError(try world.step(seconds: 0.05, moving: moves)) {
            XCTAssertEqual($0 as? PhysicsError, .simulationFailed)
        }
        XCTAssertThrowsError(try world.characterState(of: first)) {
            XCTAssertEqual($0 as? PhysicsError, .simulationFailed)
        }
        XCTAssertThrowsError(try world.step(seconds: 0.05)) {
            XCTAssertEqual($0 as? PhysicsError, .simulationFailed)
        }
    }

    func testBoundedValidationAndRecoveryAtMaximumPopulation() throws {
        let world = try PhysicsWorld(maxBodies: 1, gravity: .zero)
        let other = try PhysicsWorld(maxBodies: 1)
        let foreign = try actor(other, x: 2)
        let stale = try actor(world, x: 0)
        try world.removeCharacter(stale)
        let moves = try (0..<PhysicsWorld.maximumCharacters).map { i in
            input(try actor(world, x: Float(2 * i)), 1)
        }
        let first = moves[0]
        let initial = try world.characterState(of: first.character)
        func reject(_ batch: [PhysicsCharacterInput], _ error: PhysicsError, bytes: Int = PhysicsWorld.characterStepScratchBoundBytes) throws {
            XCTAssertThrowsError(try world.step(seconds: 0.01, moving: batch, scratchBudgetBytes: bytes)) {
                XCTAssertEqual($0 as? PhysicsError, error)
            }
            XCTAssertEqual(try world.characterState(of: first.character), initial)
            XCTAssertEqual(world.peakScratchBytes, 0)
        }
        try reject([], .invalidInput)
        try reject(moves + [first], .invalidInput)
        try reject([first, moves[1], first], .invalidInput)
        try reject([first, input(moves[1].character, .nan)], .invalidInput)
        try reject([first, input(stale, 0)], .invalidCharacter)
        try reject([first, input(foreign, 0)], .invalidCharacter)
        try reject(moves, .capacityReached, bytes: PhysicsWorld.characterStepScratchBoundBytes - 1)
        try world.setScratchWorkingLimit(bytes: 1)
        try world.step(seconds: 0.01, moving: moves.reversed())
        for (i, move) in moves.enumerated() {
            XCTAssertEqual(try world.characterState(of: move.character).transform.position.x,
                           Float(2 * i) + 0.01, accuracy: 0.00001)
        }
        XCTAssertTrue(world.needsScratchRecovery)
        XCTAssertThrowsError(try world.step(seconds: 0.01, moving: moves)) {
            XCTAssertEqual($0 as? PhysicsError, .capacityReached)
        }
        try world.setScratchWorkingLimit(bytes: world.peakScratchBytes)
        try world.step(seconds: 0.01, moving: [first])
        XCTAssertEqual(try world.characterState(of: moves[1].character).transform.position.x, 2.01, accuracy: 0.00001)
    }
}
