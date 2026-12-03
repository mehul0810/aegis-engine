@testable import AegisCore
import XCTest

final class WalkabilityTileTests: XCTestCase {
    func testRejectsUnsupportedVersionInvalidShapeAndOversizedTile() {
        XCTAssertNil(WalkabilityTile(version: 2, width: 1, height: 1, walkable: [true]))
        for (width, height) in [(0, 0), (-1, 1), (1, -1), (Int.max, 2), (2, Int.max),
                                (WalkabilityTile.maximumCellCount + 1, 1), (1, 1)] {
            XCTAssertNil(WalkabilityTile(version: 1, width: width, height: height, walkable: []))
        }
        XCTAssertNil(WalkabilityTile(version: 1, width: 1, height: 1, walkable: [true, false]))
        let overLimit = WalkabilityTile.maximumCellCount + 1
        XCTAssertNil(WalkabilityTile(version: 1, width: overLimit, height: 1,
                                     walkable: Array(repeating: true, count: overLimit)))
    }

    func testEqualLengthDetoursUseFixedNeighborOrderInBothDirections() throws {
        let tile = try XCTUnwrap(WalkabilityTile(version: 1, width: 3, height: 3, walkable: [
            true, true,  true,
            true, false, true,
            true, true,  true
        ]))
        XCTAssertEqual(tile.route(from: [0, 1], to: [2, 1], maximumExpansions: 9),
                       .path([[0, 1], [0, 2], [1, 2], [2, 2], [2, 1]]))
        XCTAssertEqual(tile.route(from: [2, 1], to: [0, 1], maximumExpansions: 9),
                       .path([[2, 1], [2, 2], [1, 2], [0, 2], [0, 1]]))
    }

    func testEndpointsAreCheckedEvenWithZeroBudget() throws {
        let tile = try XCTUnwrap(WalkabilityTile(version: 1, width: 3, height: 1,
                                                 walkable: [true, true, false]))
        for outside: WalkabilityTile.Cell in [[-1, 0], [3, 0], [0, 1], [.max, .min]] {
            XCTAssertEqual(tile.route(from: outside, to: [0, 0], maximumExpansions: 0), .outsideTile)
            XCTAssertEqual(tile.route(from: [0, 0], to: outside, maximumExpansions: 0), .outsideTile)
        }
        XCTAssertEqual(tile.route(from: [0, 0], to: [0, 0], maximumExpansions: 0), .path([[0, 0]]))
        XCTAssertEqual(tile.route(from: [2, 0], to: [2, 0], maximumExpansions: 0), .unreachable)
        XCTAssertEqual(tile.route(from: [0, 0], to: [2, 0], maximumExpansions: 0), .unreachable)
        XCTAssertEqual(tile.route(from: [2, 0], to: [0, 0], maximumExpansions: 0), .unreachable)
        XCTAssertEqual(tile.route(from: [0, 0], to: [1, 0], maximumExpansions: 0), .outOfBudget)
    }

    func testDisconnectedIslandsNeverConnectAcrossRowEndsOrDiagonals() throws {
        let tile = try XCTUnwrap(WalkabilityTile(version: 1, width: 3, height: 2, walkable: [
            false, true,  true,
            true,  false, false
        ]))
        XCTAssertEqual(tile.route(from: [2, 0], to: [0, 1], maximumExpansions: 1), .outOfBudget)
        XCTAssertEqual(tile.route(from: [2, 0], to: [0, 1], maximumExpansions: 2), .unreachable)
    }

    func testMaximumLengthCorridorHonorsExactExpansionBudget() throws {
        let count = WalkabilityTile.maximumCellCount
        let tile = try XCTUnwrap(WalkabilityTile(version: 1, width: count, height: 1,
                                                 walkable: Array(repeating: true, count: count)))
        let goal = WalkabilityTile.Cell(count - 1, 0)
        XCTAssertEqual(tile.route(from: [0, 0], to: goal, maximumExpansions: UInt(count - 2)), .outOfBudget)
        let expected = (0..<count).map { WalkabilityTile.Cell($0, 0) }
        XCTAssertEqual(tile.route(from: [0, 0], to: goal, maximumExpansions: UInt(count - 1)), .path(expected))
        XCTAssertEqual(tile.route(from: [0, 0], to: goal, maximumExpansions: .max), .path(expected))
    }
}
