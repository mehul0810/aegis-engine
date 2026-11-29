import AegisMetal
import simd
import XCTest

final class StreetEnvironmentTests: XCTestCase {
    func testFiniteLinearRadianceLimits() throws {
        let environment = try XCTUnwrap(StreetEnvironment(upperRadiance: [0, 1, 32], lowerRadiance: [32, 0, 2]))
        XCTAssertEqual(environment.upperRadiance, [0, 1, 32])
        XCTAssertEqual(environment.lowerRadiance, [32, 0, 2])
        for value: Float in [.nan, .infinity, -.infinity, -0.01, 32.01] {
            for channel in 0..<3 {
                var color = SIMD3<Float>.zero
                color[channel] = value
                XCTAssertNil(StreetEnvironment(upperRadiance: color, lowerRadiance: .zero))
                XCTAssertNil(StreetEnvironment(upperRadiance: .zero, lowerRadiance: color))
            }
        }
    }

    func testGradientDiffuseIntegralAgainstSphereSampling() {
        let upper = SIMD3<Float>(0.6, 1, 2), lower = SIMD3<Float>(10, 5, 2)
        let mean = (upper + lower) * 0.5
        let directions: [SIMD3<Float>] = [[0, 1, 0], [0, -1, 0], [1, 0, 0],
                                          simd_normalize([0.7, -0.4, 0.59])]
        let count = 16_384
        for normal in directions {
            var sampled = SIMD3<Float>.zero
            for i in 0..<count {
                let y = 1 - 2 * (Float(i) + 0.5) / Float(count)
                let radial = sqrt(max(0, 1 - y * y)), phi = Float(i) * 2.39996323
                let direction = SIMD3(radial * cos(phi), y, radial * sin(phi))
                let radiance = mean + (upper - lower) * (direction.y * 0.5)
                sampled += radiance * max(0, simd_dot(normal, direction)) * (4 / Float(count))
            }
            let analytic = mean + (upper - lower) * (normal.y / 3)
            XCTAssertEqual(sampled.x, analytic.x, accuracy: 0.003)
            XCTAssertEqual(sampled.y, analytic.y, accuracy: 0.003)
            XCTAssertEqual(sampled.z, analytic.z, accuracy: 0.003)
        }
    }
}
