import AegisCore
import XCTest

final class PlanarVelocityTests: XCTestCase {
    func testAccelerationBrakingAndReversalAreBounded() throws {
        let moving = try XCTUnwrap(PlanarVelocity.advance(current: .zero, target: [4, 0], acceleration: 2, duration: 0.5))
        XCTAssertEqual(moving.x, 1, accuracy: 0.00001)
        let braking = try XCTUnwrap(PlanarVelocity.advance(current: moving, target: [-4, 0], acceleration: 2, duration: 0.25))
        XCTAssertEqual(braking.x, 0.5, accuracy: 0.00001)
        XCTAssertEqual(PlanarVelocity.advance(current: moving, target: [1, 0], acceleration: 0, duration: 1), moving)
    }

    func testInvalidInputsAndLargeValues() throws {
        XCTAssertNil(PlanarVelocity.advance(current: [.nan, 0], target: .zero, acceleration: 1, duration: 1))
        XCTAssertNil(PlanarVelocity.advance(current: .zero, target: .zero, acceleration: -1, duration: 1))
        XCTAssertNil(PlanarVelocity.advance(current: .zero, target: .zero, acceleration: 1, duration: 0))
        let extreme = try XCTUnwrap(PlanarVelocity.advance(current: [.greatestFiniteMagnitude, 0], target: [-.greatestFiniteMagnitude, 0], acceleration: 1, duration: 1))
        XCTAssertTrue(extreme.x.isFinite)
    }
}
