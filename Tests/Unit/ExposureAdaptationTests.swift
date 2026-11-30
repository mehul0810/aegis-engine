import AegisCore
import XCTest

final class ExposureAdaptationTests: XCTestCase {
    func testDarkerAndBrighterReadingsUseLogStopsAndSeparateRates() throws {
        var exposure = try XCTUnwrap(ExposureAdaptation())
        for _ in 0..<10 { exposure.update(luminance: 0.045, elapsedSeconds: 0.1) }
        XCTAssertEqual(exposure.stops, 2, accuracy: 0.0001)
        XCTAssertEqual(exposure.update(luminance: 0.72, elapsedSeconds: 3), 1.6, accuracy: 0.0001)
        for _ in 0..<10 { exposure.update(luminance: 0.72, elapsedSeconds: 0.1) }
        XCTAssertEqual(exposure.stops, -2, accuracy: 0.0001)
        exposure.reset()
        XCTAssertEqual(exposure.stops, 0)
    }

    func testInvalidReadingsHoldAndExtremesStayWithinSupportedStops() throws {
        XCTAssertNil(ExposureAdaptation(initialStops: .nan))
        XCTAssertNil(ExposureAdaptation(targetLuminance: 0))
        XCTAssertNil(ExposureAdaptation(brightenStopsPerSecond: .infinity))
        var exposure = try XCTUnwrap(ExposureAdaptation(initialStops: 1))
        for luminance: Float? in [nil, .nan, .infinity, 0, -1] {
            XCTAssertEqual(exposure.update(luminance: luminance, elapsedSeconds: 1), 1)
        }
        XCTAssertEqual(exposure.update(luminance: 0.01, elapsedSeconds: .nan), 1)
        for _ in 0..<100 { exposure.update(luminance: Float.leastNormalMagnitude, elapsedSeconds: 0.1) }
        XCTAssertEqual(exposure.stops, 8)
        for _ in 0..<100 { exposure.update(luminance: Float.greatestFiniteMagnitude, elapsedSeconds: 0.1) }
        XCTAssertEqual(exposure.stops, -8)
        exposure.reset()
        XCTAssertEqual(exposure.stops, 1)
    }
}
