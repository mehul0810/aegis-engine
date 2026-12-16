import AegisCore
import XCTest

final class ProgressiveScatter2DTests: XCTestCase {
    func testIndependentReloadAndCoarsePrefix() {
        let first = ProgressiveScatter2D(seed: 0)
        let points = (0..<128).map { first.point(at: UInt32($0)) }
        XCTAssertEqual(points[0] * 16_777_216, [8_068_557, 14_819_496])
        XCTAssertEqual(points[1] * 16_777_216, [3_956_087, 7_602_613])
        XCTAssertNotEqual(ProgressiveScatter2D(seed: 1).point(at: 0), points[0])
        let next = ProgressiveScatter2D(seed: 0)
        for i in (0..<32).reversed() {
            XCTAssertEqual(next.point(at: UInt32(i)), points[i])
        }
        for halfX in [false, true] {
            for halfY in [false, true] {
                let count = points.prefix(32).filter { ($0.x < 0.5) == halfX && ($0.y < 0.5) == halfY }.count
                XCTAssertTrue((6...10).contains(count))
            }
        }
    }

    func testPatchBoundariesAreHalfOpen() {
        for seed: UInt64 in [0, 1, 1 << 32, .max] {
            let patch = ProgressiveScatter2D(seed: seed)
            for index: UInt32 in [0, 1, .max - 1, .max] {
                let point = patch.point(at: index)
                XCTAssertTrue((0..<1).contains(point.x) && (0..<1).contains(point.y))
            }
        }
    }
}
