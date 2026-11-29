import AegisPlatform
import XCTest

final class NativeStreetFrameRateTests: XCTestCase {
    func testOnlySupportedPresentationRequestsAreAccepted() {
        XCTAssertEqual(NativeStreetFrameRate(rawValue: 30), .thirty)
        XCTAssertEqual(NativeStreetFrameRate(rawValue: 60), .sixty)
        for invalid in [-1, 0, 29, 31, 59, 61, 120] {
            XCTAssertNil(NativeStreetFrameRate(rawValue: invalid))
        }
    }
}
