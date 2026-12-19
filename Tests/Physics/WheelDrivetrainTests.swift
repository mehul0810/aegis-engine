import AegisPhysics
import XCTest

final class WheelDrivetrainTests: XCTestCase {
    private func makeWheel() throws -> WheelDrivetrain {
        try XCTUnwrap(.init(radius: 0.35, inertia: 2, driveTorque: 400,
                            brakeTorque: 1_200, slipStiffness: 1_000, maximumSteerRadians: 0.5))
    }

    func testAccelerationSteeringAndBraking() throws {
        var wheel = try makeWheel()
        var speed: Float = 0
        for _ in 0..<300 {
            let output = try XCTUnwrap(wheel.step(seconds: 0.01, input: .init(throttle: 1, steering: 1),
                normal: [0, 1, 0], forward: [1, 0, 0], relativeVelocity: [speed, 0, 0],
                normalLoad: 4_000, friction: 1))
            XCTAssertLessThan(output.forward.z, -0.4)
            speed += output.longitudinalForce * 0.01 / 1_000
        }
        let accelerated = speed
        XCTAssertGreaterThan(accelerated, 1)
        for _ in 0..<300 {
            let output = try XCTUnwrap(wheel.step(seconds: 0.01, input: .disconnected,
                normal: [0, 1, 0], forward: [1, 0, 0], relativeVelocity: [speed, 0, 0],
                normalLoad: 4_000, friction: 1))
            speed += output.longitudinalForce * 0.01 / 1_000
        }
        XCTAssertLessThan(abs(speed), accelerated)
    }

    func testContactLossAndCombinedGrip() throws {
        var wheel = try makeWheel()
        let airborne = try XCTUnwrap(wheel.step(seconds: 0.01, input: .init(throttle: 1),
            normal: [0, 1, 0], forward: [1, 0, 0], relativeVelocity: .zero,
            normalLoad: 0, friction: 1))
        XCTAssertEqual(airborne.longitudinalForce, 0)
        XCTAssertGreaterThan(airborne.angularVelocity, 0)
        let grounded = try XCTUnwrap(wheel.step(seconds: 0.01, input: .init(),
            normal: [0, 1, 0], forward: [1, 0, 0], relativeVelocity: .zero,
            normalLoad: 100, friction: 1, lateralRequest: 100))
        XCTAssertLessThanOrEqual(hypot(grounded.longitudinalForce, grounded.lateralForce), 100.001)
    }

    func testInvalidInputDoesNotMutateWheel() throws {
        var wheel = try makeWheel()
        XCTAssertNil(wheel.step(seconds: .nan, input: .init(), normal: [0, 1, 0],
                                forward: [1, 0, 0], relativeVelocity: .zero, normalLoad: 0, friction: 1))
        XCTAssertEqual(wheel.angularVelocity, 0)
    }

    func testSeatChoosesFirstClearExitAndRetainsOccupantOnQueryFailure() {
        enum Query: Error { case stale }
        var seat = VehicleSeat()
        let left: SIMD3<Float> = [-1, 0, 0]
        let right = -left
        XCTAssertTrue(seat.enter())
        for invalid in [[left, [Float.nan, 0, 0]], [left, .zero], [left, left * 3], Array(repeating: left, count: 9)] {
            XCTAssertNil(seat.exit(candidates: invalid, maximumDistance: 2) { _ in
                XCTFail("Invalid list reached collision query")
                return true
            })
        }
        XCTAssertThrowsError(try seat.exit(candidates: [left], maximumDistance: 2) { _ in throw Query.stale })
        XCTAssertNil(seat.exit(candidates: [left, right], maximumDistance: 2) { _ in false })
        XCTAssertEqual(seat.state, .occupied)
        var checked: [SIMD3<Float>] = []
        XCTAssertEqual(seat.exit(candidates: [left, right, [0, 0, 1]], maximumDistance: 1) {
            checked.append($0)
            return $0 == right
        }, right)
        XCTAssertEqual(checked, [left, right])
        XCTAssertEqual(seat.state, .empty)
        XCTAssertNil(seat.exit(candidates: [right], maximumDistance: 1) { _ in true })
    }

    func testSeatRejectsBlockedExitAndDuplicateTransitions() {
        var seat = VehicleSeat()
        XCTAssertFalse(seat.exit(clearance: true))
        XCTAssertTrue(seat.enter())
        XCTAssertFalse(seat.enter())
        XCTAssertFalse(seat.exit(clearance: false))
        XCTAssertEqual(seat.state, .occupied)
        XCTAssertTrue(seat.exit(clearance: true))
        XCTAssertEqual(seat.state, .empty)
    }
}
