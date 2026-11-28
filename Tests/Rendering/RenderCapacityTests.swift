import AegisMetal
import XCTest

final class RenderCapacityTests: XCTestCase {
    func testNative4KPlanAndOddRowAlignment() throws {
        let plan = try XCTUnwrap(OffscreenFramePlan(width: 3840, height: 2160,
                                                   maximumBufferBytes: .max, budgetBytes: .max))
        XCTAssertEqual(plan.readbackStride, 15_360)
        XCTAssertEqual(plan.readbackBytes, 33_177_600)
        XCTAssertEqual(plan.estimatedTotalBytes, 99_532_800)
        let hdr = try XCTUnwrap(OffscreenFramePlan(width: 3840, height: 2160, maximumBufferBytes: .max,
                                                  budgetBytes: 192 * 1024 * 1024, hdr: true))
        XCTAssertEqual(hdr.estimatedTotalBytes, 165_888_000)
        XCTAssertNil(OffscreenFramePlan(width: 3840, height: 2160, maximumBufferBytes: .max,
                                        budgetBytes: 128 * 1024 * 1024, hdr: true))
        let odd = try XCTUnwrap(OffscreenFramePlan(width: 65, height: 1,
                                                  maximumBufferBytes: 512, budgetBytes: 1032))
        XCTAssertEqual(odd.readbackStride, 512)
        XCTAssertEqual(odd.estimatedTotalBytes, 1032)
    }

    func testRejectsOverflowAndBudgetExcess() {
        for (width, height) in [(0, 1), (1, -1), (Int.max, 1), (1, Int.max)] {
            XCTAssertNil(OffscreenFramePlan(width: width, height: height,
                                            maximumBufferBytes: .max, budgetBytes: .max))
        }
        XCTAssertNil(OffscreenFramePlan(width: 65, height: 1, maximumBufferBytes: 511, budgetBytes: 1032))
        XCTAssertNil(OffscreenFramePlan(width: 65, height: 1, maximumBufferBytes: 512, budgetBytes: 1031))
    }
}
