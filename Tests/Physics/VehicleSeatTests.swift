import AegisPhysics
import XCTest
import simd

final class VehicleSeatTests: XCTestCase {
    private let anchor = SIMD3<Float>(0, -0.75, 0)
    private let side = SIMD3<Float>(2.5, 0, 0)

    private func parked(yaw: Float = 0) throws -> (PhysicsWorld, PhysicsBody, PhysicsCharacter) {
        let world = try PhysicsWorld(maxBodies: 6)
        _ = try world.createBox(position: [0, -0.5, 0], halfExtent: [4, 0.5, 4], motion: .stationary)
        let rotation = simd_quatf(angle: yaw, axis: [0, 1, 0])
        let car = try world.createBox(position: [0, 0.75, 0], halfExtent: [0.8, 0.2, 1.2],
                                      motion: .dynamic, mass: 1_000, rotation: rotation.vector)
        let driver = try world.createCapsuleCharacter(feet: rotation.act(side), radius: 0.3, cylinderHalfHeight: 0.6)
        return (world, car, driver)
    }

    func testThinWallAndOtherCharactersBlockBothDirections() throws {
        let (world, car, driver) = try parked()
        func enter() throws -> Bool {
            try world.enterVehicle(car, character: driver, seatFeet: anchor, maximumDistance: 3)
        }
        func exit() throws -> SIMD3<Float>? {
            try world.exitVehicle(car, character: driver, offsets: [side], maximumDistance: 3)
        }
        // Misses a centre ray but intersects the shoulder of a standing capsule.
        let wall = try world.createBox(position: [1.5, 1.3, 0.25], halfExtent: [0.05, 0.1, 0.05], motion: .stationary)
        XCTAssertTrue(try world.isCapsuleClear(feet: side, radius: 0.3, cylinderHalfHeight: 0.6))
        XCTAssertFalse(try enter())
        try world.remove(wall)
        let peer = try world.createCapsuleCharacter(feet: [1.5, 0, 0], radius: 0.3, cylinderHalfHeight: 0.6)
        XCTAssertFalse(try enter())
        try world.removeCharacter(peer)
        _ = try world.createBox(position: [1.5, 1, 0], halfExtent: [0.05, 1, 1], motion: .queryOnly)
        XCTAssertTrue(try enter())
        let blocker = try world.createCapsuleCharacter(feet: side, radius: 0.3, cylinderHalfHeight: 0.6)
        XCTAssertNil(try exit())
        XCTAssertNil(try world.exitVehicle(car, character: blocker, offsets: [-side], maximumDistance: 3))
        XCTAssertFalse(try world.enterVehicle(car, character: blocker, seatFeet: anchor, maximumDistance: 3))
        XCTAssertEqual(try world.driver(of: car), driver)
        try world.removeCharacter(blocker)
        let door = try world.createBox(position: [1.5, 1, 0], halfExtent: [0.05, 1, 1], motion: .kinematic)
        XCTAssertNil(try exit())
        try world.remove(door)
        XCTAssertEqual(try exit(), side)
        XCTAssertEqual(try world.characterState(of: driver).transform.position, side)
    }

    func testOccupiedSlotReservedUntilValidExitAndStaleChassisRejected() throws {
        let (world, car, driver) = try parked(yaw: .pi / 2)
        try world.setCharacterFloorSnap(0, for: driver)
        XCTAssertTrue(try world.enterVehicle(car, character: driver, seatFeet: anchor, maximumDistance: 3))
        XCTAssertThrowsError(try world.clone()) { XCTAssertEqual($0 as? PhysicsError, .charactersCannotBeCloned) }
        XCTAssertThrowsError(try world.removeCharacter(driver))
        XCTAssertThrowsError(try world.remove(car))
        for i in 1..<PhysicsWorld.maximumCharacters {
            _ = try world.createCapsuleCharacter(feet: [10, 0, Float(i)], radius: 0.3, cylinderHalfHeight: 0.6)
        }
        XCTAssertThrowsError(try world.createCapsuleCharacter(feet: .zero, radius: 0.3, cylinderHalfHeight: 0.6)) {
            XCTAssertEqual($0 as? PhysicsError, .capacityReached)
        }
        for offsets in [[side, [.nan, 0, 0]], Array(repeating: side, count: 9), [[0.3, 0, 0]], [[5, 0, 0]]] {
            XCTAssertNil(try world.exitVehicle(car, character: driver, offsets: offsets, maximumDistance: 6))
            XCTAssertEqual(try world.driver(of: car), driver)
        }
        let feet = try XCTUnwrap(world.exitVehicle(car, character: driver, offsets: [side], maximumDistance: 3))
        XCTAssertEqual(feet.z, -2.5, accuracy: 0.001)
        XCTAssertNil(try world.driver(of: car))
        try world.remove(car)
        _ = try world.createBox(position: .zero, halfExtent: [1, 1, 1], motion: .dynamic)
        XCTAssertThrowsError(try world.enterVehicle(car, character: driver, seatFeet: anchor, maximumDistance: 3)) {
            XCTAssertEqual($0 as? PhysicsError, .invalidBody)
        }
        XCTAssertEqual(try world.characterState(of: driver).transform.position, feet)
    }

    func testResumedDriverRetainsOriginalCreationOrder() throws {
        func replay(batch: Bool, reverse: Bool) throws -> [PhysicsCharacterState] {
            let (world, car, driver) = try parked()
            let peer = try world.createCapsuleCharacter(feet: [3.5, 0, 0], radius: 0.3, cylinderHalfHeight: 0.6)
            XCTAssertTrue(try world.enterVehicle(car, character: driver, seatFeet: anchor, maximumDistance: 3))
            XCTAssertEqual(try world.exitVehicle(car, character: driver, offsets: [side], maximumDistance: 3), side)
            try world.remove(car)
            let a = PhysicsCharacterInput(character: driver, horizontalVelocity: [3, 0, 0], headingRadians: 0)
            let b = PhysicsCharacterInput(character: peer, horizontalVelocity: [-2, 0, 0], headingRadians: 0)
            var states = [PhysicsCharacterState]()
            for _ in 0..<12 {
                if batch {
                    try world.step(seconds: 1 / 60, moving: [b, a])
                } else {
                    for move in reverse ? [b, a] : [a, b] {
                        try world.moveCharacter(move.character, horizontalVelocity: move.horizontalVelocity,
                                                headingRadians: 0, seconds: 1 / 60)
                    }
                    try world.step(seconds: 1 / 60)
                }
                states += [try world.characterState(of: driver), try world.characterState(of: peer)]
            }
            return states
        }
        let reference = try replay(batch: false, reverse: false)
        XCTAssertNotEqual(try replay(batch: false, reverse: true), reference)
        XCTAssertEqual(try replay(batch: true, reverse: true), reference)
    }

    func testMovingChassisRefusesHandoff() throws {
        let (world, car, driver) = try parked()
        try world.applyImpulse([100, 0, 0], to: car)
        XCTAssertFalse(try world.enterVehicle(car, character: driver, seatFeet: anchor, maximumDistance: 3))
        try world.applyImpulse([-100, 0, 0], to: car)
        XCTAssertTrue(try world.enterVehicle(car, character: driver, seatFeet: anchor, maximumDistance: 3))
        try world.applyImpulse([100, 0, 0], to: car)
        XCTAssertNil(try world.exitVehicle(car, character: driver, offsets: [side], maximumDistance: 3))
        XCTAssertEqual(try world.driver(of: car), driver)
    }

    func testPreviewDoesNotReserveDoorOrTransferOwnership() throws {
        let (world, car, driver) = try parked()
        func preview() throws -> Bool {
            try world.canEnterVehicle(car, character: driver, seatFeet: anchor, maximumDistance: 3)
        }
        func wall() throws -> PhysicsBody {
            try world.createBox(position: [1.5,1,0], halfExtent: [0.05,1,1], motion: .stationary)
        }
        let before = try world.characterState(of: driver)
        XCTAssertTrue(try preview())
        XCTAssertEqual(try world.characterState(of: driver), before)
        XCTAssertNil(try world.driver(of: car))
        let first = try wall()
        XCTAssertFalse(try preview())
        XCTAssertFalse(try world.enterVehicle(car, character: driver, seatFeet: anchor, maximumDistance: 3))
        XCTAssertEqual(try world.characterState(of: driver), before)
        try world.remove(first)
        XCTAssertTrue(try world.enterVehicle(car, character: driver, seatFeet: anchor, maximumDistance: 3))
        func landing(_ offsets: [SIMD3<Float>]) throws -> SIMD3<Float>? {
            try world.previewVehicleExit(car, character: driver, offsets: offsets, maximumDistance: 3)
        }
        XCTAssertNil(try landing(Array(repeating: side, count: 9)))
        XCTAssertEqual(try landing([side]), side)
        let second = try wall()
        XCTAssertNil(try landing([side]))
        XCTAssertEqual(try landing([side, -side]), -side)
        XCTAssertNil(try world.exitVehicle(car, character: driver, offsets: [side], maximumDistance: 3))
        XCTAssertEqual(try world.driver(of: car), driver)
        try world.remove(second)
        XCTAssertEqual(try world.exitVehicle(car, character: driver, offsets: [side], maximumDistance: 3), side)
        XCTAssertEqual(try world.characterState(of: driver).transform.position, side)
        XCTAssertNil(try landing([side]))
        XCTAssertThrowsError(try world.canEnterVehicle(car, character: driver, seatFeet: anchor, maximumDistance: .nan))
        try world.remove(car)
        XCTAssertThrowsError(try preview())
        XCTAssertThrowsError(try landing([side]))
    }
}
