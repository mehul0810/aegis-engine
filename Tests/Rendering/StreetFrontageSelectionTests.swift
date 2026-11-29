@testable import AegisMetal
import XCTest

final class StreetFrontageSelectionTests: XCTestCase {
    func testSelectionMergesAndClipsBoundedRuns() throws {
        let selection = try XCTUnwrap(StreetFrontageSelection(indices: [2, 3, 7], instanceCount: 10))
        XCTAssertEqual(selection.runs, [2..<4, 7..<8])
        func split(_ visible: Range<Int>) -> [String] {
            var result: [String] = []
            selection.forEach(in: visible) { range, selected in
                result.append("\(range.lowerBound)..<\(range.upperBound):\(selected)")
            }
            return result
        }
        XCTAssertEqual(split(0..<10), ["0..<2:false", "2..<4:true", "4..<7:false", "7..<8:true", "8..<10:false"])
        XCTAssertEqual(split(3..<7), ["3..<4:true", "4..<7:false"])
        XCTAssertEqual(split(4..<7), ["4..<7:false"])
        XCTAssertEqual(split(7..<8), ["7..<8:true"])
        XCTAssertEqual(split(8..<8), [])
        // A single surviving side, or lintel alone, is still valid.
        XCTAssertEqual(StreetFrontageSelection(indices: [2, 7], instanceCount: 10)?.runs, [2..<3, 7..<8])
        XCTAssertEqual(StreetFrontageSelection(indices: [7], instanceCount: 10)?.runs, [7..<8])
    }

    func testInvalidOrUnboundedSelectionsAreRejected() {
        for indices in [[], [-1], [10], [3, 3], [4, 2], [1, 2, 3, 4], [Int.max]] {
            XCTAssertNil(StreetFrontageSelection(indices: indices, instanceCount: 10))
        }
        XCTAssertNil(StreetFrontageSelection(indices: [0], instanceCount: 0))
    }
}
