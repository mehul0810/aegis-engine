import AegisCore
import XCTest

final class SecondaryMotionCadenceTests: XCTestCase {
    func testThresholdsHoldAcrossJitterAndCutsRefreshImmediately() throws {
        var policy = try XCTUnwrap(SecondaryMotionCadence(fullMetres: 3, reducedMetres: 4, reducedStride: 3))
        XCTAssertEqual(policy.advance(distanceMetres: 4), true)
        XCTAssertFalse(policy.reduced)
        XCTAssertEqual(policy.advance(distanceMetres: 5), true)
        XCTAssertEqual(policy.advance(distanceMetres: 3.1), false)
        XCTAssertEqual(policy.advance(distanceMetres: 4), false)
        XCTAssertEqual(policy.advance(distanceMetres: 5), true)
        XCTAssertTrue(policy.reduced)
        XCTAssertEqual(policy.advance(distanceMetres: 3), true)
        XCTAssertFalse(policy.reduced)
        XCTAssertEqual(policy.advance(distanceMetres: 5), true)
        XCTAssertEqual(policy.advance(distanceMetres: 5, cut: true), true)
        XCTAssertEqual(policy.advance(distanceMetres: 3.5, cut: true), true)
        XCTAssertFalse(policy.reduced)
    }

    func testRejectedInputsAndPreviewCannotAdvanceAcceptedState() throws {
        XCTAssertNil(SecondaryMotionCadence(fullMetres: -1, reducedMetres: 4, reducedStride: 2))
        XCTAssertNil(SecondaryMotionCadence(fullMetres: 4, reducedMetres: 4, reducedStride: 2))
        XCTAssertNil(SecondaryMotionCadence(fullMetres: 3, reducedMetres: .infinity, reducedStride: 2))
        XCTAssertNil(SecondaryMotionCadence(fullMetres: 3, reducedMetres: 4, reducedStride: 1))
        var policy = try XCTUnwrap(SecondaryMotionCadence(fullMetres: 0, reducedMetres: 1, reducedStride: .max))
        XCTAssertEqual(policy.advance(distanceMetres: 2), true)
        var preview = policy
        XCTAssertEqual(preview.advance(distanceMetres: 0), true)
        for invalid: Float in [-1, .nan, .infinity] {
            XCTAssertNil(policy.advance(distanceMetres: invalid, cut: true))
        }
        XCTAssertTrue(policy.reduced)
        for _ in 1..<255 { XCTAssertEqual(policy.advance(distanceMetres: 2), false) }
        XCTAssertEqual(policy.advance(distanceMetres: 2), true)
    }
}
