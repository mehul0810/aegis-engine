import AegisCore
import XCTest

final class HeightfieldSeamTests: XCTestCase {
    private func tile(_ origin: SIMD3<Double>, cells: Int = 2, spacing: Float = 1,
                      height: (Int, Int) -> Float) throws -> HeightfieldTile {
        let world = try XCTUnwrap(WorldPosition(meters: origin))
        var samples: [Float] = []
        for z in -1...(cells + 1) {
            for x in -1...(cells + 1) { samples.append(height(x, z)) }
        }
        return try XCTUnwrap(HeightfieldTile(origin: world, cellsX: cells, cellsZ: cells,
            spacing: SIMD2(repeating: spacing), haloHeights: samples))
    }

    func testEqualDetailSeamInBothDirectionsWithRebasedVerticalOrigin() throws {
        let left = try tile([1e12, 100, -1e12]) { x, z in Float(x + z) }
        let right = try tile([1e12 + 2, 101, -1e12]) { x, z in Float(x + z + 1) }
        for seam in [left.seam(across: .east, to: right), right.seam(across: .west, to: left)] {
            let result = try XCTUnwrap(seam)
            XCTAssertEqual(result.comparedVertices, 3)
            XCTAssertEqual(result.maximumHeightDifference, 0)
            XCTAssertEqual(result.maximumNormalDifference, 0)
        }
        let shifted = try tile([1e12 + 2, 101.125, -1e12]) { x, z in Float(x + z + 1) }
        XCTAssertEqual(try XCTUnwrap(left.seam(across: .east, to: shifted)).maximumHeightDifference, 0.125)
    }

    func testMixedDetailRejectsBeforeStitchThenMatchesEmittedBorder() throws {
        let fine = try tile([0, 0, 0], cells: 4) { x, z in Float(x * x + z * z) / 8 }
        let coarse = try tile([4, 0, 0], cells: 2, spacing: 2) { x, z in
            Float((4 + x * 2) * (4 + x * 2) + z * 2 * z * 2) / 8
        }
        XCTAssertNil(fine.seam(across: .east, to: coarse))
        let stitched = try XCTUnwrap(fine.transitioning(edge: .east, toCoarser: coarse))
        let report = try XCTUnwrap(stitched.seam(across: .east, to: coarse))
        XCTAssertEqual(report.comparedVertices, 3)
        XCTAssertEqual(report.maximumHeightDifference, 0)
        XCTAssertEqual(report.maximumNormalDifference, 0)
        XCTAssertEqual(report, try XCTUnwrap(coarse.seam(across: .west, to: stitched)))
    }

    func testRejectsMissingAlignmentAndCollapsedWorldGrid() throws {
        let west = try tile(.zero) { _, _ in 0 }
        let gap = try tile([2.1, 0, 0]) { _, _ in 0 }
        let partial = try tile([2, 0, 1]) { _, _ in 0 }
        XCTAssertNil(west.seam(across: .east, to: gap))
        XCTAssertNil(west.seam(across: .east, to: partial))
        let collapsed = try tile([1e20, 0, 0]) { _, _ in 0 }
        XCTAssertNil(collapsed.seam(across: .east, to: collapsed))
        let differingNormals = try tile([2, 0, 0]) { x, _ in Float(x * 2) }
        let report = try XCTUnwrap(west.seam(across: .east, to: differingNormals))
        XCTAssertEqual(report.maximumHeightDifference, 0)
        XCTAssertGreaterThan(report.maximumNormalDifference, 0)
    }
}
