import AegisCore
import XCTest

final class AdaptiveDetailTests: XCTestCase {
    func testStableTransitionsAndPressure() {
        var detail = AdaptiveDetail()
        func sample(_ ms: Double?, _ count: Int, floor: Bool = true, pressure: Bool = false, recover: Bool = true) {
            for _ in 0..<count {
                detail.observe(gpuMS: ms, budgetMS: 33, atResolutionFloor: floor,
                               underPressure: pressure, allowRecovery: recover)
            }
        }
        sample(100, 40, floor: false)
        sample(100, 3)
        sample(.nan, 1)
        sample(100, 3)
        XCTAssertEqual(detail.tier, .full)
        sample(100, 1)
        XCTAssertEqual(detail.tier, .balanced)
        sample(100, 4)
        XCTAssertEqual(detail.tier, .constrained)
        sample(10, 50, recover: false)
        sample(10, 29)
        XCTAssertEqual(detail.tier, .constrained)
        sample(10, 1)
        XCTAssertEqual(detail.tier, .balanced)
        sample(10, 30)
        XCTAssertEqual(detail.tier, .full)
        sample(nil, 1, pressure: true)
        XCTAssertEqual(detail.tier, .constrained)
    }
}
