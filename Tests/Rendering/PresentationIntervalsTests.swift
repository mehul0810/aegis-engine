import XCTest
@testable import AegisPlatform

final class PresentationIntervalsTests: XCTestCase {
    func testOutOfOrderCallbacksKeepSubmissionOrder() throws {
        let capture = PresentationIntervals()
        let indices = (0..<3).compactMap { _ in capture.submit() }
        capture.presented(1.06, at: indices[2])
        capture.presented(1, at: indices[0])
        capture.presented(1.03, at: indices[1])
        let result = try XCTUnwrap(capture.finish())
        XCTAssertEqual(result.intervals.count, 2)
        XCTAssertEqual(result.intervals[0], 30, accuracy: 0.000_001)
        XCTAssertEqual(result.intervals[1], 30, accuracy: 0.000_001)
        XCTAssertEqual(result.missing, 0)
        XCTAssertEqual(result.invalid, 0)
        XCTAssertNil(capture.finish())
        XCTAssertNil(capture.submit())
    }

    func testMissingInvalidAndNonMonotonicSamplesAreNotBridged() throws {
        let capture = PresentationIntervals()
        let indices = (0..<8).compactMap { _ in capture.submit() }
        capture.presented(1, at: indices[0])
        capture.presented(2, at: indices[2])
        capture.presented(0, at: indices[3])
        capture.presented(.nan, at: indices[4])
        capture.presented(3, at: indices[5])
        capture.presented(2.5, at: indices[6])
        capture.presented(2.6, at: indices[7])
        let result = try XCTUnwrap(capture.finish())
        XCTAssertEqual(result.missing, 1)
        XCTAssertEqual(result.invalid, 2)
        XCTAssertEqual(result.invalidPairs, 1)
        XCTAssertEqual(result.intervals.count, 1)
        XCTAssertEqual(result.intervals[0], 100, accuracy: 0.000_001)
    }

    func testSubmissionBoundAndExcessInterval() throws {
        let capture = PresentationIntervals()
        for _ in 0..<PresentationIntervals.limit { XCTAssertNotNil(capture.submit()) }
        XCTAssertNil(capture.submit())
        capture.presented(1, at: 0)
        capture.presented(3602, at: 1)
        let result = try XCTUnwrap(capture.finish())
        XCTAssertEqual(result.submitted, PresentationIntervals.limit)
        XCTAssertEqual(result.missing, PresentationIntervals.limit - 2)
        XCTAssertEqual(result.invalidPairs, 1)
        XCTAssertEqual(result.excluded, 1)
    }
}
