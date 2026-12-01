import XCTest
import simd
@testable import AegisCore

final class MonotoneCubicTests: XCTestCase {
    func testEndpointsRetainExactFloatBits() throws {
        let previous = SIMD3<Float>(-2, 0, 7)
        let start = SIMD3<Float>(-0.0, 1, -1)
        let end = SIMD3<Float>(3, -0.0, 5)
        let next = SIMD3<Float>(4, 2, 9)
        let first = try XCTUnwrap(MonotoneCubic.sample(
            previous: previous, start: start, end: end, next: next, progress: 0))
        let last = try XCTUnwrap(MonotoneCubic.sample(
            previous: previous, start: start, end: end, next: next, progress: 1))
        for i in 0..<3 {
            XCTAssertEqual(first[i].bitPattern, start[i].bitPattern)
            XCTAssertEqual(last[i].bitPattern, end[i].bitPattern)
        }
    }

    func testSharedTangentAcrossLoopSeamAndOrdinaryKey() throws {
        // The cyclic seam passes through key 0, with matching nonzero secants.
        let keys: [Float] = [0, 1, 3, -1]
        let h: Float = 1 / 1024
        func sample(_ a: Int, _ b: Int, _ c: Int, _ d: Int, _ t: Float) throws -> Float {
            try XCTUnwrap(MonotoneCubic.sample(
                previous: SIMD3(repeating: keys[a]), start: SIMD3(repeating: keys[b]),
                end: SIMD3(repeating: keys[c]), next: SIMD3(repeating: keys[d]), progress: t)).x
        }
        let seamBefore = try sample(2, 3, 0, 1, 1 - h)
        let seamAfter = try sample(3, 0, 1, 2, h)
        XCTAssertEqual((keys[0] - seamBefore) / h, (seamAfter - keys[0]) / h, accuracy: 0.01)
        XCTAssertEqual((seamAfter - keys[0]) / h, 1, accuracy: 0.01)
        let keyBefore = try sample(3, 0, 1, 2, 1 - h)
        let keyAfter = try sample(0, 1, 2, 3, h)
        XCTAssertEqual((keys[1] - keyBefore) / h, (keyAfter - keys[1]) / h, accuracy: 0.01)
        XCTAssertEqual((keyAfter - keys[1]) / h, 4 / 3, accuracy: 0.01)
    }

    func testSegmentsStayWithinBoundsIncludingExtremaAndExtremeValues() throws {
        let largest = Float.greatestFiniteMagnitude
        let tiny = Float.leastNonzeroMagnitude
        let cases: [(SIMD3<Float>, SIMD3<Float>, SIMD3<Float>, SIMD3<Float>)] = [
            ([-3, 10, 1], [0, 3, 1], [2, -4, 1], [4, -9, -2]),
            ([2, -4, 0], [1, 0, 2], [0, -4, 3], [2, 4, -2]),
            ([-largest, largest, -tiny], [largest, -largest, 0],
             [-largest, largest, tiny], [largest, -largest, 2 * tiny]),
        ]
        for (previous, start, end, next) in cases {
            for step in 0...256 {
                let value = try XCTUnwrap(MonotoneCubic.sample(
                    previous: previous, start: start, end: end, next: next,
                    progress: Float(step) / 256))
                for i in 0..<3 {
                    XCTAssertTrue(value[i].isFinite)
                    XCTAssertGreaterThanOrEqual(value[i], min(start[i], end[i]))
                    XCTAssertLessThanOrEqual(value[i], max(start[i], end[i]))
                }
            }
        }
        // A local maximum has a zero derivative on either side.
        let zero = SIMD3<Float>.zero
        let peak = SIMD3<Float>(repeating: 1)
        let nearPeak = try XCTUnwrap(MonotoneCubic.sample(
            previous: zero, start: zero, end: peak, next: zero, progress: 1 - 1 / 1024))
        XCTAssertLessThan(1 - nearPeak.x, 0.00001)
    }

    func testRejectsNonfiniteKeysAndInvalidProgressEvenAtEndpoints() {
        let valid = SIMD3<Float>.zero
        for bad in [Float.nan, .infinity, -.infinity] {
            for position in 0..<4 {
                for component in 0..<3 {
                    var keys = [valid, valid, valid, valid]
                    keys[position][component] = bad
                    for progress: Float in [0, 0.5, 1] {
                        XCTAssertNil(MonotoneCubic.sample(
                            previous: keys[0], start: keys[1], end: keys[2], next: keys[3],
                            progress: progress))
                    }
                }
            }
        }
        for progress: Float in [-0.01, 1.01, .nan, .infinity, -.infinity] {
            XCTAssertNil(MonotoneCubic.sample(
                previous: valid, start: valid, end: valid, next: valid, progress: progress))
        }
    }
}
