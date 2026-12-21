import AegisCore
import XCTest
import simd

final class RingContactSurfaceTests: XCTestCase {
    func testInnerOuterAndSignedTravel() throws {
        let ring = try XCTUnwrap(RingContactSurface(radius: 0.5, tubeRadius: 0.02,
            axis: [0, 0, 2], radialReference: [3, 0, 1]))
        for side: Float in [-1, 1] {
            let arc = side * Float.pi / 4
            let inner = try XCTUnwrap(ring.contact(arcMeters: arc, sectionRadians: .pi))
            XCTAssertLessThan(simd_distance(inner.position, [0, 0.48 * side, 0]), 1e-6)
            XCTAssertLessThan(simd_distance(inner.normal, [0, -side, 0]), 1e-6)
            XCTAssertLessThan(simd_distance(inner.tangent, [-side, 0, 0]), 1e-6)
            let top = try XCTUnwrap(ring.contact(arcMeters: arc, sectionRadians: .pi / 2))
            XCTAssertLessThan(simd_distance(top.position, [0, 0.5 * side, 0.02]), 1e-6)
        }
        XCTAssertEqual(ring.contact(arcMeters: 0, sectionRadians: 0)?.position, [0.52, 0, 0])
    }

    func testRoundedHalfTurnEndpointsCoincideAndRejectNextFloat() throws {
        let ring = try XCTUnwrap(RingContactSurface(radius: 0.175, tubeRadius: 0.018,
            axis: [0,0,1], radialReference: [1,0,0]))
        let half = Float.pi * ring.radius
        let left = try XCTUnwrap(ring.contact(arcMeters: -half, sectionRadians: -.pi))
        XCTAssertEqual(left, ring.contact(arcMeters: half, sectionRadians: .pi))
        XCTAssertEqual(left.normal, [1,0,0])
        for sign: Float in [-1,1] {
            XCTAssertNil(ring.contact(arcMeters: sign * half.nextUp, sectionRadians: 0))
            XCTAssertNil(ring.contact(arcMeters: 0, sectionRadians: sign * Float.pi.nextUp))
        }
        let large = try XCTUnwrap(RingContactSurface(radius: 2e38, tubeRadius: 1e36,
            axis: [0,0,1], radialReference: [1,0,0]))
        XCTAssertNil(large.contact(arcMeters: .infinity, sectionRadians: 0))
        XCTAssertNotNil(large.contact(arcMeters: .greatestFiniteMagnitude, sectionRadians: 0))
    }

    func testRejectMalformedFramesAndRecover() throws {
        for v: SIMD3<Float> in [.zero, [0,0,1], [0.00001,0,1], [.nan,1,0], [0,.infinity,0]] {
            XCTAssertNil(RingContactSurface(radius: 1, tubeRadius: 0.1, axis: [0,0,1], radialReference: v))
            XCTAssertNil(RingContactSurface(radius: 1, tubeRadius: 0.1, axis: v, radialReference: [0,0,1]))
        }
        for radius: Float in [-1, 0, 0.01, 0.1, .infinity, .nan, .greatestFiniteMagnitude] {
            XCTAssertNil(RingContactSurface(radius: radius, tubeRadius: 0.1, axis: [0,0,1], radialReference: [1,0,0]))
        }
        let ring = try XCTUnwrap(RingContactSurface(radius: 1, tubeRadius: 0.1,
            axis: [0,0,1], radialReference: [1,0,0]))
        for bad: Float in [.nan, .infinity, -.infinity, 3.2, -3.2] {
            XCTAssertNil(ring.contact(arcMeters: bad, sectionRadians: 0))
            XCTAssertNil(ring.contact(arcMeters: 0, sectionRadians: bad))
        }
        XCTAssertNotNil(ring.contact(arcMeters: -.pi, sectionRadians: .pi))
    }
}
