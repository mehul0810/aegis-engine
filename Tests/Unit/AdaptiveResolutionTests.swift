import AegisCore
import XCTest

final class AdaptiveResolutionTests: XCTestCase {
    func testFeedback() {
        var policy = AdaptiveResolution(budgetMilliseconds: 33)!
        func frame(_ time: Double?, _ increase: Bool = true) -> SIMD2<Int>? {
            policy.input(width: 3840, height: 2160, spatialAvailable: true,
                         previousGPUTimeMS: time, allowIncrease: increase)
        }
        for _ in 0..<4 { XCTAssertNil(frame(40)) }
        XCTAssertNil(frame(.nan))
        for _ in 0..<3 { XCTAssertNil(frame(40)) }
        for _ in 0..<4 { XCTAssertEqual(frame(40), SIMD2(2880, 1620)) }
        for _ in 0..<60 { XCTAssertEqual(frame(40), SIMD2(1920, 1080)) }
        for _ in 0..<40 { XCTAssertEqual(frame(14), SIMD2(1920, 1080)) }
        for _ in 0..<40 { XCTAssertEqual(frame(5, false), SIMD2(1920, 1080)) }
        for _ in 0..<29 { XCTAssertEqual(frame(5), SIMD2(1920, 1080)) }
        for _ in 0..<30 { XCTAssertEqual(frame(5), SIMD2(2880, 1620)) }
        XCTAssertNil(frame(5))
    }

    func testConstraintsAndFailure() {
        XCTAssertNil(AdaptiveResolution(budgetMilliseconds: .infinity))
        XCTAssertNil(AdaptiveResolution(budgetMilliseconds: 0))
        var policy = AdaptiveResolution(budgetMilliseconds: 33)!
        func repeatLoad(_ w: Int, _ h: Int, available: Bool = true) -> SIMD2<Int>? {
            var last: SIMD2<Int>?
            for _ in 0..<5 {
                last = policy.input(width: w, height: h, spatialAvailable: available, previousGPUTimeMS: 50)
            }
            return last
        }
        XCTAssertNil(repeatLoad(.max, -1))
        XCTAssertNil(repeatLoad(4096, 4096))
        XCTAssertNil(repeatLoad(1001, 600))
        XCTAssertNil(repeatLoad(1002, 600, available: false))
        XCTAssertEqual(repeatLoad(1002, 600), SIMD2(501, 300))
        policy.rejectScaler()
        XCTAssertNil(repeatLoad(1002, 600))
        XCTAssertNil(policy.input(width: 1024, height: 576, spatialAvailable: true, previousGPUTimeMS: 50))
        XCTAssertEqual(repeatLoad(1024, 576), SIMD2(768, 432))
        XCTAssertNil(repeatLoad(1024, 576, available: false))
    }
}
