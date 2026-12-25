import AegisCore
import XCTest

final class CinematicLookTests: XCTestCase {
    private func grade() throws -> CinematicLook.Grade {
        var entries = [SIMD3<Float>]()
        for blue in 0...1 {
            for green in 0...1 {
                for red in 0...1 { entries.append([Float(red) / 2, Float(green), Float(blue)]) }
            }
        }
        return try XCTUnwrap(CinematicLook.Grade(dimension: 2, domain: 1, entries: entries))
    }

    func testNeutralGradeAndHdrResidualDuringFade() throws {
        let look = try XCTUnwrap(CinematicLook(grade: grade(), gradeStrength: 1, bloom: nil))
        let colors: [SIMD3<Float>] = [[0.5, 0.25, 0.75], [2, 0.125, 4], [0, 0, 0]]
        let budget = try XCTUnwrap(look.requiredWorkingBytes(width: 3, height: 1, amount: 1))
        func apply(_ amount: Float) throws -> [SIMD3<Float>] {
            try XCTUnwrap(look.process(colors, width: 3, height: 1, exposureStops: 0,
                                       amount: amount, maximumWorkingBytes: budget))
        }
        XCTAssertEqual(try apply(0), colors)
        XCTAssertEqual(try apply(0.5), [[0.375, 0.25, 0.75], [1.75, 0.125, 4], [0, 0, 0]])
        XCTAssertEqual(try apply(1), [[0.25, 0.25, 0.75], [1.5, 0.125, 4], [0, 0, 0]])
        XCTAssertEqual(CinematicLook.neutral.process(colors, width: 3, height: 1,
            exposureStops: 8, amount: 1, maximumWorkingBytes: 0), colors)
        XCTAssertNil(look.process(colors, width: 3, height: 1, exposureStops: 0,
                                  amount: 1, maximumWorkingBytes: budget - 1))
    }

    func testBloomHasBoundedHaloAndUsesExposedLuminanceWithoutDoubleExposure() throws {
        let bloom = try XCTUnwrap(CinematicLook.Bloom(threshold: 1, strength: 1, radius: 1))
        let look = try XCTUnwrap(CinematicLook(grade: nil, gradeStrength: 0, bloom: bloom))
        var input = Array(repeating: SIMD3<Float>.zero, count: 25)
        input[12] = SIMD3(repeating: 4)
        let budget = try XCTUnwrap(look.requiredWorkingBytes(width: 5, height: 5, amount: 1))
        let output = try XCTUnwrap(look.process(input, width: 5, height: 5, exposureStops: 0,
                                               amount: 1, maximumWorkingBytes: budget))
        XCTAssertGreaterThan(output[12].x, 4)
        XCTAssertGreaterThan(output[11].x, 0)
        XCTAssertEqual(output[11], output[13])
        XCTAssertEqual(output[7], output[17])
        XCTAssertEqual(output[0], .zero)
        XCTAssertEqual(output.map(\.x).reduce(0, +), 7, accuracy: 0.0001)
        let dark = [SIMD3<Float>(repeating: 0.75)]
        XCTAssertEqual(look.process(dark, width: 1, height: 1, exposureStops: 0, amount: 1,
                                    maximumWorkingBytes: budget), dark)
        let exposed = try XCTUnwrap(look.process(dark, width: 1, height: 1,
            exposureStops: 1, amount: 1, maximumWorkingBytes: budget))
        // Extract the unexposed 0.25 above exposed threshold; ToneMap applies 2x later.
        XCTAssertEqual(exposed[0].x, 1, accuracy: 0.0001)
        let huge = [SIMD3<Float>(repeating: 65_504)]
        XCTAssertEqual(look.process(huge, width: 1, height: 1, exposureStops: 8,
                                    amount: 1, maximumWorkingBytes: budget), huge)
    }

    func testInvalidTablesDimensionsAndInputsAreRefusedBeforeOutput() throws {
        let look = try XCTUnwrap(CinematicLook(grade: grade(), gradeStrength: 1, bloom: nil))
        let color = [SIMD3<Float>(repeating: 0.25)]
        for dimension in [0, 1, 34, Int.max] {
            XCTAssertNil(CinematicLook.Grade(dimension: dimension, domain: 1, entries: []))
        }
        XCTAssertNil(CinematicLook.Grade(dimension: 2, domain: 1,
                                         entries: Array(repeating: [.nan, 0, 0], count: 8)))
        XCTAssertNil(CinematicLook.Grade(dimension: 2, domain: 1, entries: color))
        XCTAssertNil(CinematicLook.Bloom(threshold: .nan, strength: 1, radius: 2))
        XCTAssertNil(CinematicLook.Bloom(threshold: 1, strength: 1, radius: 9))
        XCTAssertNil(look.process(color, width: Int.max, height: 1, exposureStops: 0,
                                  amount: 1, maximumWorkingBytes: .max))
        XCTAssertNil(look.process(color, width: 1_024, height: 1_024, exposureStops: 0,
                                  amount: 1, maximumWorkingBytes: .max))
        for (pixel, amount, stops): (SIMD3<Float>, Float, Float) in [
            ([.infinity, 0, 0], 1, 0), ([0, -1, 0], 1, 0), ([0, 0, 0], .nan, 0), ([0, 0, 0], 1, 9)
        ] {
            XCTAssertNil(look.process([pixel], width: 1, height: 1, exposureStops: stops,
                                      amount: amount, maximumWorkingBytes: 64))
        }
    }
}
