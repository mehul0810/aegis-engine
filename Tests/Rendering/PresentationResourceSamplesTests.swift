import XCTest
@testable import AegisPlatform

final class PresentationResourceSamplesTests: XCTestCase {
    func testThrottlesReadsAndTracksIndependentPeaksThroughFinish() {
        var samples = PresentationResourceSamples()
        samples.record(at: 10) {
            .init(processBytes: 300, metalBytes: 100, thermalState: .nominal)
        }
        samples.record(at: 10.5) {
            XCTFail("A submission inside the one-second interval should not query the counters")
            return .init(processBytes: 900, metalBytes: 900, thermalState: .critical)
        }
        samples.record(at: 11) {
            .init(processBytes: nil, metalBytes: 200, thermalState: .serious)
        }
        samples.record(at: 11.1, final: true) {
            .init(processBytes: 250, metalBytes: 120, thermalState: .fair)
        }

        XCTAssertEqual(samples.count, 3)
        XCTAssertEqual(samples.missingProcessReadings, 1)
        XCTAssertEqual(samples.peakProcessBytes, 300)
        XCTAssertEqual(samples.peakMetalBytes, 200)
        XCTAssertTrue(samples.description.contains("start nominal, highest serious, finish fair"))
    }

    func testMissingReadingsStayUnavailableAndInvalidClockDoesNotSample() {
        var samples = PresentationResourceSamples()
        XCTAssertNil(samples.peakMetalBytes)
        samples.record(at: 10) {
            .init(processBytes: nil, metalBytes: 5, thermalState: .nominal)
        }
        for timestamp in [Double.nan, .infinity, 9] {
            samples.record(at: timestamp, final: true) {
                XCTFail("An invalid or decreasing clock should not query the counters")
                return .init(processBytes: 500, metalBytes: 500, thermalState: .critical)
            }
        }
        XCTAssertEqual(samples.count, 1)
        XCTAssertEqual(samples.missingProcessReadings, 1)
        XCTAssertNil(samples.peakProcessBytes)
        XCTAssertTrue(samples.description.contains("Highest sampled process physical footprint (bytes): unavailable"))
    }
}
