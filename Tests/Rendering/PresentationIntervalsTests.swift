import XCTest
@testable import AegisPlatform

final class PresentationIntervalsTests: XCTestCase {
    private func record(_ capture: PresentationIntervals, _ timestamp: Double, at index: Int,
                        width: Int = 3840, height: Int = 2160) {
        capture.presented(timestamp, at: index, width: width, height: height)
    }

    func testRenderPathCountsOnlyFinitePositivePresentations() throws {
        let recorder = PresentationIntervals()
        let first = try XCTUnwrap(recorder.submit())
        let paired = try XCTUnwrap(recorder.submit())
        let invalid = try XCTUnwrap(recorder.submit())
        _ = try XCTUnwrap(recorder.submit())
        let current = try XCTUnwrap(recorder.submit())
        recorder.presented(1.02, at: paired, width: 3840, height: 2160, renderPath: .temporal(paired: true))
        recorder.presented(1, at: first, width: 3840, height: 2160, renderPath: .temporal(paired: false))
        recorder.presented(0, at: invalid, width: 3840, height: 2160, renderPath: .temporal(paired: true))
        recorder.presented(1.08, at: current, width: 3840, height: 2160)
        let result = try XCTUnwrap(recorder.finish())
        XCTAssertEqual(result.temporalPresented, 2)
        XCTAssertEqual(result.temporalPairedPresented, 1)
        XCTAssertEqual(result.currentOnlyPresented, 1)
        XCTAssertEqual(result.missing, 1)
        XCTAssertEqual(result.invalid, 1)
        XCTAssertEqual(result.intervals.count, 1)
    }

    func testOutOfOrderCallbacksKeepSubmissionOrder() throws {
        let capture = PresentationIntervals()
        let indices = (0..<3).compactMap { _ in capture.submit() }
        XCTAssertEqual(capture.pendingCallbacks, 3)
        record(capture, 1.06, at: indices[2])
        record(capture, 9, at: indices[2])
        record(capture, 9, at: 3)
        XCTAssertEqual(capture.pendingCallbacks, 2)
        record(capture, 1, at: indices[0])
        record(capture, 1.03, at: indices[1])
        XCTAssertEqual(capture.pendingCallbacks, 0)
        let result = try XCTUnwrap(capture.finish())
        XCTAssertEqual(result.intervals.count, 2)
        XCTAssertEqual(result.intervals[0], 30, accuracy: 0.000_001)
        XCTAssertEqual(result.intervals[1], 30, accuracy: 0.000_001)
        XCTAssertEqual(result.missing, 0)
        XCTAssertEqual(result.invalid, 0)
        XCTAssertEqual(result.dimensions, .fixed(.init(width: 3840, height: 2160)))
        XCTAssertEqual(result.dimensionsDescription, "fixed at 3840 × 2160")
        XCTAssertNil(capture.finish())
        XCTAssertNil(capture.submit())
    }

    func testMissingInvalidAndNonMonotonicSamplesAreNotBridged() throws {
        let capture = PresentationIntervals()
        let indices = (0..<8).compactMap { _ in capture.submit() }
        record(capture, 1, at: indices[0])
        record(capture, 2, at: indices[2])
        record(capture, 0, at: indices[3], width: 1, height: 1)
        record(capture, .nan, at: indices[4])
        record(capture, 3, at: indices[5])
        record(capture, 2.5, at: indices[6])
        record(capture, 2.6, at: indices[7])
        XCTAssertEqual(capture.pendingCallbacks, 1)
        let result = try XCTUnwrap(capture.finish())
        XCTAssertEqual(capture.pendingCallbacks, 0)
        XCTAssertEqual(result.missing, 1)
        XCTAssertEqual(result.invalid, 2)
        XCTAssertEqual(result.invalidPairs, 1)
        XCTAssertEqual(result.dimensions, .incomplete(.init(width: 3840, height: 2160)))
        XCTAssertEqual(result.intervals.count, 1)
        XCTAssertEqual(result.intervals[0], 100, accuracy: 0.000_001)
    }

    func testPauseBoundarySkipsOnlyTheIntervalAcrossResume() throws {
        let recorder = PresentationIntervals()
        let first = try XCTUnwrap(recorder.submit())
        let second = try XCTUnwrap(recorder.submit())
        let resumed = try XCTUnwrap(recorder.submit(startsSegment: true))
        let following = try XCTUnwrap(recorder.submit())
        record(recorder, 1.01, at: second)
        record(recorder, 20.02, at: following)
        record(recorder, 1, at: first)
        record(recorder, 20, at: resumed)
        let result = try XCTUnwrap(recorder.finish())
        XCTAssertEqual(result.segmentBreaks, 1)
        XCTAssertEqual(result.intervals.count, 2)
        XCTAssertEqual(result.intervals.first ?? 0, 10, accuracy: 0.000_001)
        XCTAssertEqual(result.intervals.last ?? 0, 20, accuracy: 0.000_001)
        XCTAssertEqual(result.dimensions, .incomplete(.init(width: 3840, height: 2160)))
    }

    func testSubmissionBoundAndExcessInterval() throws {
        let capture = PresentationIntervals()
        for _ in 0..<PresentationIntervals.limit { XCTAssertNotNil(capture.submit()) }
        XCTAssertNil(capture.submit())
        record(capture, 1, at: 0)
        record(capture, 3602, at: 1)
        let result = try XCTUnwrap(capture.finish())
        XCTAssertEqual(result.submitted, PresentationIntervals.limit)
        XCTAssertEqual(result.missing, PresentationIntervals.limit - 2)
        XCTAssertEqual(result.invalidPairs, 1)
        XCTAssertEqual(result.excluded, 1)
        XCTAssertEqual(result.dimensions, .incomplete(.init(width: 3840, height: 2160)))
    }

    func testMixedDimensionsAreDetectedEvenIfOriginalSizeReturns() throws {
        let capture = PresentationIntervals()
        for _ in 0..<3 { XCTAssertNotNil(capture.submit()) }
        record(capture, 3, at: 2)
        record(capture, 1, at: 0)
        record(capture, 2, at: 1, width: 1280, height: 720)
        let result = try XCTUnwrap(capture.finish())
        XCTAssertEqual(result.dimensions, .mixed(.init(width: 3840, height: 2160),
                                                  .init(width: 1280, height: 720), incomplete: false))
        XCTAssertEqual(result.dimensionsDescription, "mixed; observed 3840 × 2160 and 1280 × 720")
        XCTAssertEqual(result.intervals.count, 2)
    }

    func testMissingAndInvalidDimensionsCannotLookLikeFixedCapture() throws {
        let capture = PresentationIntervals()
        for _ in 0..<4 { XCTAssertNotNil(capture.submit()) }
        record(capture, 1, at: 0)
        record(capture, 2, at: 1, width: 0, height: 1080)
        record(capture, 3, at: 2, width: 1280, height: 720)
        let result = try XCTUnwrap(capture.finish())
        XCTAssertEqual(result.missing, 1)
        XCTAssertEqual(result.invalidDimensions, 1)
        XCTAssertEqual(result.dimensions, .mixed(.init(width: 3840, height: 2160),
                                                  .init(width: 1280, height: 720), incomplete: true))
        XCTAssertEqual(result.dimensionsDescription, "mixed; observed 3840 × 2160 and 1280 × 720; incomplete")

        let noSamples = PresentationIntervals()
        XCTAssertEqual(try XCTUnwrap(noSamples.finish()).dimensions, .unavailable)
    }
}
