@testable import AegisPlatform
import XCTest

final class NativeStreetFrameRateTests: XCTestCase {
    func testOnlySupportedPresentationRequestsAreAccepted() {
        XCTAssertEqual(NativeStreetFrameRate(rawValue: 30), .thirty)
        XCTAssertEqual(NativeStreetFrameRate(rawValue: 60), .sixty)
        XCTAssertEqual(NativeStreetFrameRate(rawValue: 120), .oneTwenty)
        for invalid in [-1, 0, 29, 31, 59, 61, 119, 121, 240] {
            XCTAssertNil(NativeStreetFrameRate(rawValue: invalid))
        }
    }

    func testScreenMaximumAndRequestAreSeparateAndMissingScreenIsExplicit() {
        let supported = PresentationRateReport.describe(requested: 120, screenMaximum: 60)
        XCTAssertEqual(supported, "Requested cadence (FPS): 120\nWindow screen advertised maximum (FPS): 60")
        for maximum in [nil, 0, -1] as [Int?] {
            XCTAssertEqual(PresentationRateReport.describe(requested: 60, screenMaximum: maximum),
                           "Requested cadence (FPS): 60\nWindow screen advertised maximum (FPS): unavailable")
        }
    }
}
