import AegisCore
import simd
import XCTest

final class RectangularLightOpeningTests: XCTestCase {
    /// Midpoint area integration is independent of the spherical edge formula.
    private func areaReference(center: SIMD3<Double>, u: SIMD3<Double>, v: SIMD3<Double>,
                               point: SIMD3<Double>, normal: SIMD3<Double>, samples: Int = 240) -> Double {
        let cross = simd_cross(u, v)
        let area = simd_length(cross)
        let openingNormal = cross / area
        let step = 2.0 / Double(samples)
        var sum = 0.0
        for row in 0..<samples {
            for col in 0..<samples {
                let q = center - point + u * (-1 + (Double(col) + 0.5) * step)
                    + v * (-1 + (Double(row) + 0.5) * step)
                let radius2 = simd_dot(q, q)
                sum += max(0, simd_dot(normal, q)) * abs(simd_dot(openingNormal, q)) / (radius2 * radius2)
            }
        }
        return sum * area * step * step / .pi
    }

    func testBoxOcclusionMatchesThreeFaceAreaIntegral() throws {
        let box = try XCTUnwrap(AxisAlignedDiffuseBlocker(center: .zero, halfExtent: [1, 1, 1]))
        let point = SIMD3<Double>(2, -3, 2)
        let axes: [SIMD3<Double>] = [[1,0,0], [0,1,0], [0,0,1]]
        let normal = simd_normalize(-point)
        var expected = 0.0
        for i in 0..<3 {
            expected += areaReference(center: i == 1 ? -axes[i] : axes[i],
                u: axes[(i+1)%3], v: axes[(i+2)%3], point: point, normal: normal)
        }
        let actual = try XCTUnwrap(box.occlusion(at: SIMD3<Float>(point), normal: SIMD3<Float>(normal)))
        XCTAssertEqual(Double(actual), expected, accuracy: 0.00003)
        XCTAssertEqual(box.occlusion(at: SIMD3<Float>(point), normal: SIMD3<Float>(-normal)), 0)
        XCTAssertNil(box.occlusion(at: .zero, normal: [0,1,0]))
        XCTAssertNil(box.occlusion(at: [0,1,0], normal: [0,1,0]))
        XCTAssertNil(box.occlusion(at: [2,2,2], normal: .zero))
        XCTAssertNil(box.occlusion(at: [2,.nan,2], normal: [0,1,0]))
        XCTAssertNil(AxisAlignedDiffuseBlocker(center: .zero, halfExtent: [1,-1,1]))
        XCTAssertNil(AxisAlignedDiffuseBlocker(center: .zero, halfExtent: [1,.infinity,1]))
        XCTAssertGreaterThan(try XCTUnwrap(box.occlusion(at: [0,-1.001,0], normal: [0,1,0])), 0.99)
    }

    func testMatchesIndependentAreaIntegrationAcrossHorizon() throws {
        let u = SIMD3<Double>(1, 0, 0), v = SIMD3<Double>(0, 1, 0)
        let center = SIMD3<Double>(0, 0, 1)
        let opening = try XCTUnwrap(RectangularLightOpening(center: SIMD3<Float>(center),
                                                             halfU: SIMD3<Float>(u), halfV: SIMD3<Float>(v)))
        for n in [SIMD3<Double>(0, 0, 1), simd_normalize(SIMD3<Double>(1, 0, 0.25)),
                  SIMD3<Double>(1, 0, 0), simd_normalize(SIMD3<Double>(1, 1, 0.1))] {
            let expected = areaReference(center: center, u: u, v: v, point: .zero, normal: n)
            let actual = opening.diffuseVisibility(at: .zero, normal: SIMD3<Float>(n))
            XCTAssertEqual(Double(actual), expected, accuracy: 0.00003, "normal \(n)")
            XCTAssertTrue((0...1).contains(actual))
        }
        XCTAssertEqual(opening.diffuseVisibility(at: .zero, normal: [0, 0, -1]), 0)
    }

    func testRectangularRotationTranslationAndBothSides() throws {
        let u = SIMD3<Float>(0, 1.5, 0), v = SIMD3<Float>(0, 0, 0.35)
        let center = SIMD3<Float>(2, 0.5, -0.4), point = SIMD3<Float>(0, 0, 0)
        let n = simd_normalize(SIMD3<Float>(1, 0.2, -0.1))
        let opening = try XCTUnwrap(RectangularLightOpening(center: center, halfU: u, halfV: v))
        let expected = areaReference(center: SIMD3<Double>(center), u: SIMD3<Double>(u), v: SIMD3<Double>(v),
                                     point: SIMD3<Double>(point), normal: simd_normalize(SIMD3<Double>(n)))
        let observed = opening.diffuseVisibility(at: point, normal: n)
        XCTAssertEqual(Double(observed), expected, accuracy: 0.00003)
        let translation = SIMD3<Float>(8192, -4096, 2048)
        let moved = try XCTUnwrap(RectangularLightOpening(center: center + translation, halfU: u, halfV: v))
        XCTAssertEqual(moved.diffuseVisibility(at: point + translation, normal: n), observed, accuracy: 0.00005)
        XCTAssertEqual(opening.diffuseVisibility(at: center * 2, normal: -n), observed, accuracy: 0.000001)
    }

    func testInvalidAndDegenerateInputs() throws {
        XCTAssertNil(RectangularLightOpening(center: [.nan, 0, 0], halfU: [1, 0, 0], halfV: [0, 1, 0]))
        XCTAssertNil(RectangularLightOpening(center: .zero, halfU: .zero, halfV: [0, 1, 0]))
        XCTAssertNil(RectangularLightOpening(center: .zero, halfU: [1, 0, 0], halfV: [1, 1, 0]))
        XCTAssertNil(RectangularLightOpening(center: .zero, halfU: [1, 0, 0], halfV: [0, .infinity, 0]))
        let opening = try XCTUnwrap(RectangularLightOpening(center: [0, 0, 1], halfU: [1, 0, 0], halfV: [0, 1, 0]))
        XCTAssertEqual(opening.diffuseVisibility(at: [.nan, 0, 0], normal: [0, 0, 1]), 0)
        XCTAssertEqual(opening.diffuseVisibility(at: .zero, normal: [0, 0, .infinity]), 0)
        XCTAssertEqual(opening.diffuseVisibility(at: .zero, normal: .zero), 0)
        XCTAssertEqual(opening.diffuseVisibility(at: .zero, normal: [0, 0, 2]), 0)
        XCTAssertEqual(opening.diffuseVisibility(at: [0, 0, 1], normal: [0, 0, 1]), 0)
        XCTAssertEqual(opening.diffuseVisibility(at: [3, 0, 1], normal: [0, 0, 1]), 0)
    }

    func testLargeFiniteCoordinatesAndNearOpening() throws {
        let large: Float = 1e30
        let opening = try XCTUnwrap(RectangularLightOpening(center: [large, 0, 1],
                                                             halfU: [2, 0, 0], halfV: [0, 2, 0]))
        let nearby = opening.diffuseVisibility(at: [large, 0, 0.001], normal: [0, 0, 1])
        XCTAssertGreaterThan(nearby, 0.7)
        let nearPlane = opening.diffuseVisibility(at: [large, 0, 0.999], normal: [0, 0, 1])
        XCTAssertGreaterThan(nearPlane, 0.99)
        XCTAssertLessThanOrEqual(nearPlane, 1)
    }

    func testNearHorizonAndCornerBoundaryAgainstAreaIntegration() throws {
        let center = SIMD3<Double>(0, 0, 1), u = SIMD3<Double>(1, 0, 0), v = SIMD3<Double>(0, 1, 0)
        let opening = try XCTUnwrap(RectangularLightOpening(center: SIMD3<Float>(center),
                                                             halfU: SIMD3<Float>(u), halfV: SIMD3<Float>(v)))
        for normal in [simd_normalize(SIMD3<Double>(1, 0, 0.000001)),
                       simd_normalize(SIMD3<Double>(1, 0, -0.000001)),
                       simd_normalize(SIMD3<Double>(1, 1, 0.000001)),
                       simd_normalize(SIMD3<Double>(1, 1, -0.000001))] {
            let expected = areaReference(center: center, u: u, v: v, point: .zero, normal: normal)
            let actual = opening.diffuseVisibility(at: .zero, normal: SIMD3<Float>(normal))
            XCTAssertEqual(Double(actual), expected, accuracy: 0.00003, "normal \(normal)")
            XCTAssertTrue((0...1).contains(actual))
        }
    }
}
