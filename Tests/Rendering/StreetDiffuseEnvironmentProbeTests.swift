import AegisMetal
import simd
import XCTest

final class StreetDiffuseEnvironmentProbeTests: XCTestCase {
    func testConstantEnvironmentIsDirectionIndependent() throws {
        let color = SIMD3<Float>(1.25, 2.0, 0.5)
        let pixels = [SIMD3<Float>](repeating: color, count: 32 * 16)
        let probe = try XCTUnwrap(StreetDiffuseEnvironmentProbe(width: 32, height: 16, linearRGB: pixels))

        XCTAssertEqual(StreetDiffuseEnvironmentProbe.logicalUniformBytes, 144)
        for normal: SIMD3<Float> in [[0, 1, 0], [0, -1, 0], [1, 0, 0], simd_normalize([0.2, -0.6, 0.77])] {
            XCTAssertEqual(try XCTUnwrap(probe.diffuseRadiance(normal: normal)).x, color.x, accuracy: 1e-6)
            XCTAssertEqual(try XCTUnwrap(probe.diffuseRadiance(normal: normal)).y, color.y, accuracy: 1e-6)
            XCTAssertEqual(try XCTUnwrap(probe.diffuseRadiance(normal: normal)).z, color.z, accuracy: 1e-6)
        }
    }

    func testLowOrderDiffuseAgainstIndependentSphereIntegral() throws {
        let width = 128, height = 64
        let axis = simd_normalize(SIMD3<Float>(-0.45, 0.72, 0.53))
        func radiance(_ direction: SIMD3<Float>) -> SIMD3<Float> {
            let lobe = pow(max(0, simd_dot(axis, direction)), 4)
            return [1.1 + 0.35 * direction.x + 0.2 * direction.y + 0.8 * lobe,
                    0.75 + 0.18 * direction.y + 0.3 * lobe,
                    0.5 + 0.12 * direction.z + 0.2 * lobe]
        }
        var pixels = [SIMD3<Float>](); pixels.reserveCapacity(width * height)
        for y in 0..<height {
            let theta = Float.pi * (Float(y) + 0.5) / Float(height)
            for x in 0..<width {
                let longitude = 2 * Float.pi * (Float(x) + 0.5) / Float(width) - Float.pi
                let direction = SIMD3(sin(theta) * cos(longitude), cos(theta), sin(theta) * sin(longitude))
                pixels.append(radiance(direction))
            }
        }
        let probe = try XCTUnwrap(StreetDiffuseEnvironmentProbe(width: width, height: height, linearRGB: pixels))

        let normals: [SIMD3<Float>] = [[0, 1, 0], [0, -1, 0], [1, 0, 0],
                                      simd_normalize([0.3, 0.7, -0.4]),
                                      simd_normalize([-0.5, 0.2, 0.8])]
        let sampleCount = 65_536
        for normal in normals {
            var oracle = SIMD3<Double>.zero
            for i in 0..<sampleCount {
                let z = 1 - 2 * (Double(i) + 0.5) / Double(sampleCount)
                let radius = sqrt(max(0, 1 - z * z))
                let angle = Double(i) * 2.399963229728653
                let direction = SIMD3<Float>(Float(radius * cos(angle)), Float(z), Float(radius * sin(angle)))
                let cosine = max(0, simd_dot(normal, direction))
                let sample = radiance(direction)
                oracle += SIMD3<Double>(Double(sample.x), Double(sample.y), Double(sample.z)) * Double(cosine)
            }
            oracle *= 4 * Double.pi / Double(sampleCount)
            let expected = SIMD3<Float>(Float(oracle.x / Double.pi), Float(oracle.y / Double.pi), Float(oracle.z / Double.pi))
            let actual = try XCTUnwrap(probe.diffuseRadiance(normal: normal))
            XCTAssertEqual(actual.x, expected.x, accuracy: 0.035)
            XCTAssertEqual(actual.y, expected.y, accuracy: 0.035)
            XCTAssertEqual(actual.z, expected.z, accuracy: 0.035)
        }
    }

    func testInvalidInputsAndNormalsAreRejected() {
        XCTAssertNil(StreetDiffuseEnvironmentProbe(width: 7, height: 4, linearRGB: []))
        XCTAssertNil(StreetDiffuseEnvironmentProbe(width: 8, height: 4, linearRGB: []))
        XCTAssertNil(StreetDiffuseEnvironmentProbe(width: 513, height: 4, linearRGB: []))
        XCTAssertNil(StreetDiffuseEnvironmentProbe(width: 8, height: 3, linearRGB: []))

        for value: Float in [.nan, .infinity, -.infinity, -0.01, 32.01] {
            var pixels = [SIMD3<Float>](repeating: .zero, count: 8 * 4)
            pixels[3].x = value
            XCTAssertNil(StreetDiffuseEnvironmentProbe(width: 8, height: 4, linearRGB: pixels))
        }

        let probe = StreetDiffuseEnvironmentProbe(width: 8, height: 4,
                                                  linearRGB: [SIMD3<Float>](repeating: [1, 1, 1], count: 32))!
        XCTAssertNil(probe.diffuseRadiance(normal: .zero))
        XCTAssertNil(probe.diffuseRadiance(normal: [Float.nan, 0, 1]))
    }
}
