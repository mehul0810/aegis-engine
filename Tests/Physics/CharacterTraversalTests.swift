import AegisPhysics
import XCTest

final class CharacterTraversalTests: XCTestCase {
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
