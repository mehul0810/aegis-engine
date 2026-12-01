import AegisCore
import XCTest

final class HeightfieldNormalTests: XCTestCase {
    func testFlatAndTwoAxisSlopeWithAnisotropicSpacing() throws {
        let flat = try XCTUnwrap(HeightfieldNormal.sample(west: 3, east: 3, north: 3, south: 3, spacing: [1, 1]))
        XCTAssertEqual(flat, [0, 1, 0])
        // Height h(x,z) = 2x - 3z, sampled at x ±2 and z ±0.5.
        let slope = try XCTUnwrap(HeightfieldNormal.sample(west: -4, east: 4, north: 1.5, south: -1.5,
                                                         spacing: [2, 0.5]))
        let length = sqrt(Float(14))
        XCTAssertEqual(slope.x, -2 / length, accuracy: 0.000001)
        XCTAssertEqual(slope.y, 1 / length, accuracy: 0.000001)
        XCTAssertEqual(slope.z, 3 / length, accuracy: 0.000001)
    }

    func testExtremeFiniteInputsProduceFiniteUnitNormals() throws {
        let normal = try XCTUnwrap(HeightfieldNormal.sample(west: -.greatestFiniteMagnitude,
            east: .greatestFiniteMagnitude, north: .greatestFiniteMagnitude, south: -.greatestFiniteMagnitude,
            spacing: [.leastNonzeroMagnitude, .leastNonzeroMagnitude]))
        XCTAssertTrue(normal.x.isFinite && normal.y.isFinite && normal.z.isFinite)
        XCTAssertEqual(normal.x * normal.x + normal.y * normal.y + normal.z * normal.z, 1, accuracy: 0.000001)
        XCTAssertLessThan(normal.x, 0)
        XCTAssertGreaterThan(normal.z, 0)
        XCTAssertGreaterThanOrEqual(normal.y, 0)
    }

    func testInvalidInputsAreRejected() {
        let samples: [(Float, Float, Float, Float, SIMD2<Float>)] = [
            (.nan, 0, 0, 0, [1, 1]), (0, .infinity, 0, 0, [1, 1]),
            (0, 0, -.infinity, 0, [1, 1]), (0, 0, 0, .nan, [1, 1]),
            (0, 0, 0, 0, [0, 1]), (0, 0, 0, 0, [1, -1]),
            (0, 0, 0, 0, [.nan, 1]), (0, 0, 0, 0, [1, .infinity])
        ]
        for (west, east, north, south, spacing) in samples {
            XCTAssertNil(HeightfieldNormal.sample(west: west, east: east, north: north, south: south,
                                                   spacing: spacing))
        }
    }

    func testNeighboringTilesShareBoundaryNormalFromWorldSamples() throws {
        func height(_ x: Float, _ z: Float) -> Float { 0.1 * x * x + 0.2 * x * z - 0.3 * z }
        func tileNormal(localX: Float, originX: Float) throws -> SIMD3<Float> {
            let worldX = originX + localX, worldZ: Float = 5
            return try XCTUnwrap(HeightfieldNormal.sample(
                west: height(worldX - 1, worldZ), east: height(worldX + 1, worldZ),
                north: height(worldX, worldZ - 2), south: height(worldX, worldZ + 2), spacing: [1, 2]))
        }
        XCTAssertEqual(try tileNormal(localX: 8, originX: 0), try tileNormal(localX: 0, originX: 8))
    }
}
