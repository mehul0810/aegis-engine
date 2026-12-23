import XCTest
import simd
@testable import AegisCore

final class SceneDiffuseIrradianceProbeTests: XCTestCase {
    private func constant(_ radiance: SIMD3<Float>) throws -> SceneDiffuseIrradianceProbe {
        var coefficients = [SIMD4<Float>](repeating: .zero, count: SceneDiffuseIrradianceProbe.coefficientCount)
        coefficients[0] = SIMD4(radiance * (2 * sqrt(Float.pi)), 0)
        return try XCTUnwrap(SceneDiffuseIrradianceProbe(coefficients: coefficients))
    }

    func testConstantProbeMatchesAllNormalDirections() throws {
        let expected = SIMD3<Float>(0.3, 0.6, 1.2)
        let probe = try constant(expected)
        XCTAssertEqual(SceneDiffuseIrradianceProbe.logicalCoefficientBytes, 144)
        for normal in [SIMD3<Float>(1,0,0), SIMD3<Float>(0,1,0), SIMD3<Float>(0,0,-1),
                       SIMD3<Float>(1,2,3)] {
            let actual = try XCTUnwrap(probe.diffuseRadiance(normal: normal))
            XCTAssertEqual(actual.x, expected.x, accuracy: 0.00001)
            XCTAssertEqual(actual.y, expected.y, accuracy: 0.00001)
            XCTAssertEqual(actual.z, expected.z, accuracy: 0.00001)
        }
    }

    func testDirectionalCoefficientsAndLinearInterpolation() throws {
        var dark = [SIMD4<Float>](repeating: .zero, count: 9)
        var bright = dark
        dark[1] = [0, 1, 0, 0]
        bright[1] = [0, 3, 0, 0]
        let first = try XCTUnwrap(SceneDiffuseIrradianceProbe(coefficients: dark))
        let second = try XCTUnwrap(SceneDiffuseIrradianceProbe(coefficients: bright))
        let blended = try XCTUnwrap(first.interpolated(to: second, weight: 0.25))
        XCTAssertEqual(try XCTUnwrap(first.diffuseRadiance(normal: [0, 1, 0])).y, 0.4886025, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(first.diffuseRadiance(normal: [0, -1, 0])).y, 0, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(blended.diffuseRadiance(normal: [0, 1, 0])).y, 0.7329038, accuracy: 1e-6)
        XCTAssertEqual(first.interpolated(to: second, weight: 0), first)
        XCTAssertEqual(first.interpolated(to: second, weight: 1), second)
        XCTAssertNil(first.interpolated(to: second, weight: .nan))
        XCTAssertNil(first.interpolated(to: second, weight: 1.01))
    }

    func testMalformedCoefficientArraysAreRejected() throws {
        XCTAssertNil(SceneDiffuseIrradianceProbe(coefficients: Array(repeating: .zero, count: 8)))
        var coefficients = [SIMD4<Float>](repeating: .zero, count: 9)
        coefficients[4].y = .infinity
        XCTAssertNil(SceneDiffuseIrradianceProbe(coefficients: coefficients))
        coefficients[4] = [0, 0, 0, 1]
        XCTAssertNil(SceneDiffuseIrradianceProbe(coefficients: coefficients))
        coefficients[4] = [256.01, 0, 0, 0]
        XCTAssertNil(SceneDiffuseIrradianceProbe(coefficients: coefficients))
        let probe = try constant([1, 1, 1])
        XCTAssertNil(probe.diffuseRadiance(normal: .zero))
        XCTAssertNil(probe.diffuseRadiance(normal: [.nan, 0, 1]))
    }
}
