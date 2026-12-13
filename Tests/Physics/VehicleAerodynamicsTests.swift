import AegisPhysics
import XCTest

final class VehicleAerodynamicsTests: XCTestCase {
    func testDragAndDownforceFollowRelativeAirSpeedSquared() throws {
        let model = try XCTUnwrap(VehicleAerodynamics(dragArea: 1, downforceArea: 0.5, airDensity: 2))
        let slow = try XCTUnwrap(model.impulse(velocity: [10, 0, 0], wind: .zero, up: [0, 1, 0], seconds: 0.01))
        XCTAssertEqual(slow.x, -1, accuracy: 0.0001)
        XCTAssertEqual(slow.y, -0.5, accuracy: 0.0001)
        let fast = try XCTUnwrap(model.impulse(velocity: [20, 0, 0], wind: .zero, up: [0, 1, 0], seconds: 0.01))
        XCTAssertEqual(fast.x, slow.x * 4, accuracy: 0.0001)
        XCTAssertEqual(fast.y, slow.y * 4, accuracy: 0.0001)
        XCTAssertEqual(model.impulse(velocity: [10, 0, 0], wind: [10, 0, 0], up: [0, 1, 0], seconds: 0.01), SIMD3<Float>.zero)
        XCTAssertNil(model.impulse(velocity: [.nan, 0, 0], wind: .zero, up: [0, 1, 0], seconds: 0.01))
        XCTAssertNil(model.impulse(velocity: .zero, wind: .zero, up: .zero, seconds: 0.01))
        XCTAssertNil(VehicleAerodynamics(dragArea: -.infinity, downforceArea: 0))
    }

    func testActualBodySlowsAndInvalidInputsDoNotMutateIt() throws {
        let world = try PhysicsWorld(maxBodies: 1, gravity: .zero)
        let body = try world.createBox(position: .zero, halfExtent: [0.5, 0.5, 0.5], motion: .dynamic, mass: 100)
        try world.applyImpulse([1000, 0, 0], to: body)
        let model = try XCTUnwrap(VehicleAerodynamics(dragArea: 1, downforceArea: 0, airDensity: 2))
        try model.apply(in: world, to: body, point: .zero, wind: .zero, up: [0, 1, 0], seconds: 0.05)
        let after = try world.velocity(at: .zero, of: body)
        XCTAssertEqual(after.x, 9.95, accuracy: 0.001)
        XCTAssertThrowsError(try model.apply(in: world, to: body, point: .zero, wind: .zero, up: .zero, seconds: 0.05))
        XCTAssertEqual(try world.velocity(at: .zero, of: body), after)
    }
}
