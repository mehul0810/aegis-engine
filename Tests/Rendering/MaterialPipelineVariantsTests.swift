import AegisMetal
import XCTest

final class MaterialPipelineVariantsTests: XCTestCase {
    func testRejectBeforeCompilation() {
        for keys: [Int32] in [[1, 1], [-1], Array(0...8)] {
            XCTAssertThrowsError(try MaterialPipelineVariants(keys: keys) { _ in XCTFail() })
        }
    }

    func testPartialFailureAndExactDispatch() throws {
        enum Failure: Error { case unavailable }
        var calls = [Int32]()
        let variants = try MaterialPipelineVariants(keys: [0, 2, 3]) { key in
            calls.append(key)
            if key == 2 { throw Failure.unavailable }
            return key + 10
        }
        XCTAssertEqual(variants.unavailable, [2])
        for tag: Float in [1, 2, 3.1, -1, .nan, .infinity, .greatestFiniteMagnitude] {
            XCTAssertNil(variants[tag])
        }
        XCTAssertEqual(variants[0], 10)
        XCTAssertEqual(variants[3], 13)
        XCTAssertEqual(calls, [0, 2, 3])
    }
}
