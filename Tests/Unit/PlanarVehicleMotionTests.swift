import AegisCore
import XCTest

final class PlanarVehicleMotionTests: XCTestCase {
    private let config = PlanarVehicleMotion.Configuration(
        forwardSpeedLimit: 20, reverseSpeedLimit: 5,
        forwardAcceleration: 5, reverseAcceleration: 3,
        brakingAcceleration: 8, rollingResistance: 0.2,
        linearDrag: 0.02, quadraticDrag: 0.002, directionChangeDelay: 0.2
    )!

    func testAccelerationDragAndRelease() throws {
        var state = try XCTUnwrap(PlanarVehicleMotion.State())
        for _ in 0..<300 {
            state = try XCTUnwrap(PlanarVehicleMotion.advance(state, throttle: 1, seconds: 0.02, configuration: config))
        }
        XCTAssertGreaterThan(state.speed, 10)
        XCTAssertLessThanOrEqual(state.speed, config.forwardSpeedLimit)
        let moving = state.speed
        for _ in 0..<100 {
            state = try XCTUnwrap(PlanarVehicleMotion.advance(state, throttle: 0, seconds: 0.02, configuration: config))
        }
        XCTAssertGreaterThan(state.speed, 0)
        XCTAssertLessThan(state.speed, moving)
    }

    func testBrakingDirectionChangeAndReverse() throws {
        var state = try XCTUnwrap(PlanarVehicleMotion.State(speed: 1))
        for _ in 0..<20 {
            state = try XCTUnwrap(PlanarVehicleMotion.advance(state, throttle: -1, seconds: 0.02, configuration: config))
            if state.speed == 0 { break }
        }
        XCTAssertEqual(state.speed, 0)
        XCTAssertEqual(state.directionDelay, 0.2)
        for _ in 0..<5 {
            state = try XCTUnwrap(PlanarVehicleMotion.advance(state, throttle: -1, seconds: 0.02, configuration: config))
        }
        XCTAssertEqual(state.speed, 0)
        for _ in 0..<10 {
            state = try XCTUnwrap(PlanarVehicleMotion.advance(state, throttle: -1, seconds: 0.02, configuration: config))
        }
        XCTAssertLessThan(state.speed, 0)
    }

    func testSpeedLimitNeutralDelayAndMovingWithDelay() throws {
        let strong = try XCTUnwrap(PlanarVehicleMotion.Configuration(
            forwardSpeedLimit: 1, reverseSpeedLimit: 1, forwardAcceleration: 500,
            reverseAcceleration: 500, brakingAcceleration: 8, rollingResistance: 0.2,
            linearDrag: 0, quadraticDrag: 0, directionChangeDelay: 0.2))
        let rest = try XCTUnwrap(PlanarVehicleMotion.State())
        let accelerated = try XCTUnwrap(PlanarVehicleMotion.advance(rest, throttle: 1, seconds: 0.1, configuration: strong))
        XCTAssertEqual(accelerated.speed, 1)
        let delayed = try XCTUnwrap(PlanarVehicleMotion.State(directionDelay: 0.2))
        let neutral = try XCTUnwrap(PlanarVehicleMotion.advance(delayed, throttle: 0, seconds: 0.02, configuration: strong))
        XCTAssertEqual(neutral.directionDelay, 0.18, accuracy: 0.0001)
        let reverse = try XCTUnwrap(PlanarVehicleMotion.advance(neutral, throttle: -1, seconds: 0.02, configuration: strong))
        XCTAssertEqual(reverse.speed, 0)
        let overspeed = try XCTUnwrap(PlanarVehicleMotion.State(speed: 2, directionDelay: 0.2))
        let coast = try XCTUnwrap(PlanarVehicleMotion.advance(overspeed, throttle: 1, seconds: 0.1, configuration: strong))
        XCTAssertLessThan(coast.speed, 2)
        XCTAssertGreaterThan(coast.speed, 1)
        XCTAssertEqual(coast.directionDelay, 0.1, accuracy: 0.0001)
    }

    func testTaperAndBrakingMatchConfiguredRates() throws {
        let state = try XCTUnwrap(PlanarVehicleMotion.State(speed: 10))
        let powered = try XCTUnwrap(PlanarVehicleMotion.advance(state, throttle: 1, seconds: 0.02, configuration: config))
        XCTAssertEqual(powered.speed, 10 + 5 * (1 - 0.54 * 10 / 20) * 0.02, accuracy: 0.0001)
        let braking = try XCTUnwrap(PlanarVehicleMotion.advance(state, throttle: -0.5, seconds: 0.02, configuration: config))
        XCTAssertEqual(braking.speed, 10 - 8 * 0.02, accuracy: 0.0001)
    }

    func testRejectsInvalidInputsAndMaintainsStateOnFailure() throws {
        let state = try XCTUnwrap(PlanarVehicleMotion.State(speed: 3))
        XCTAssertNil(PlanarVehicleMotion.State(speed: .nan))
        XCTAssertNil(PlanarVehicleMotion.State(directionDelay: -1))
        XCTAssertNil(PlanarVehicleMotion.advance(state, throttle: .infinity, seconds: 0.02, configuration: config))
        XCTAssertNil(PlanarVehicleMotion.advance(state, throttle: 2, seconds: 0.02, configuration: config))
        XCTAssertNil(PlanarVehicleMotion.advance(state, throttle: 1, seconds: 0.11, configuration: config))
        XCTAssertEqual(state.speed, 3)
        XCTAssertEqual(PlanarVehicleMotion.advance(state, throttle: 1, seconds: 0, configuration: config), state)
        XCTAssertNil(PlanarVehicleMotion.Configuration(
            forwardSpeedLimit: 0, reverseSpeedLimit: 5, forwardAcceleration: 5,
            reverseAcceleration: 3, brakingAcceleration: 8, rollingResistance: 0,
            linearDrag: 0, quadraticDrag: 0, directionChangeDelay: 0))
    }

}
