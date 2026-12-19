import AegisCore
import XCTest

final class SectorPredictionTests: XCTestCase {
    func testReversalLargeOriginAndBoundedOptionalPriority() throws {
        let origin = try XCTUnwrap(WorldPosition(meters: [1e12, 1e12, -1e12]))
        let end = try XCTUnwrap(origin.offset(by: [100, 0, 0]))
        let bounds = try XCTUnwrap(WorldSectorLocalBounds(minimum: [-1,-1,-1], maximum: [1,1,1]))
        func sector(_ id: UInt64, _ x: Double, _ y: Double = 0, bytes: Int = 4) throws -> WorldSectorManifest {
            try .init(sectorID: id, generationID: 7, origin: XCTUnwrap(origin.offset(by: [x,y,0])),
                      localBounds: bounds, residentBytes: bytes)
        }
        let candidates = try [sector(1, 70), sector(3, 5), sector(2, 5), sector(4, 40, 3),
                              sector(5, 1, bytes: 20), sector(6, 102)]
        func predict(_ start: WorldPosition, _ goal: WorldPosition, limit: Int = 2) throws -> [UInt64] {
            try SectorPrediction.ordered(candidates, from: start, to: goal, maximumCount: limit,
                                         maximumBytes: 9).map(\.sectorID)
        }
        XCTAssertEqual(try predict(origin, end), [2, 3])
        XCTAssertEqual(try predict(end, origin, limit: 6), [1, 2])
        XCTAssertEqual(try predict(origin, origin), [])
        XCTAssertThrowsError(try predict(origin, end, limit: -1))
        for bad in [candidates + [candidates[0]], Array(repeating: candidates[0], count: 257)] {
            XCTAssertThrowsError(try SectorPrediction.ordered(bad, from: origin, to: end,
                                                             maximumCount: 1, maximumBytes: 8))
        }
    }
}
