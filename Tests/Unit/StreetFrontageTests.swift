import AegisCore
import XCTest

final class StreetFrontageTests: XCTestCase {
    func testReservationsPreserveSlotIdentityAndRoadFacing() throws {
        for edge in [StreetFrontage.Front.positiveZ, .negativeZ, .positiveX, .negativeX] {
            let strip = Bounds([-24, -24], [24, 24])
            let all = try XCTUnwrap(StreetFrontage(streetID: .max, strip: strip, front: edge,
                                                    count: 4, gap: 2))
            XCTAssertEqual(all.lots.count, 4)
            let cut = try XCTUnwrap(StreetFrontage(streetID: .max, strip: strip, front: edge,
                                                    count: 4, gap: 2, excluding: [all.lots[1].bounds]))
            XCTAssertEqual(cut.lots, [all.lots[0], all.lots[2], all.lots[3]])
            XCTAssertEqual(cut.lots.last?.id, 0xffff_ffff_0000_0003)
            for lot in cut.lots {
                XCTAssertEqual(lot.frontage - lot.center, edge.outward * 24)
                XCTAssertTrue(strip.contains(lot.frontage))
            }
        }
    }

    func testClearanceAlongAndAcrossTheStreet() throws {
        let strip = Bounds([0, 0], [20, 6])
        let reserves = [Bounds([1, 7], [4, 8]), Bounds([19, -1], [20, 1])]
        let a = try XCTUnwrap(StreetFrontage(streetID: 1, strip: strip, front: .positiveZ,
                                            count: 2, gap: 2, excluding: reserves))
        XCTAssertEqual(a.lots.map(\.bounds), [Bounds([1, 0], [9, 6])])
        let b = try XCTUnwrap(StreetFrontage(streetID: 1, strip: strip, front: .positiveZ,
                                            count: 2, gap: 2, excluding: reserves, clearance: 1))
        XCTAssertTrue(b.lots.isEmpty)
    }

    func testEndMarginsCannotDisappearAndOuterEdgesStayExact() throws {
        let remote = Bounds([1e8, 0], [1e8 + 16, 1])
        XCTAssertNil(StreetFrontage(streetID: 2, strip: remote, front: .positiveZ, count: 1, gap: 2))
        for strip in [remote, Bounds([-1e16, -1e16], [1, 1])] {
            let plan = try XCTUnwrap(StreetFrontage(streetID: 2, strip: strip, front: .positiveZ,
                                                    count: 1, gap: 0))
            XCTAssertEqual(plan.lots.first?.bounds, strip)
            XCTAssertEqual(plan.lots.first?.frontage.y, 1)
        }
    }

    func testRejectsInvalidWorkAndInsufficientPrecisionThenRecovers() {
        let strip = Bounds([0, 0], [20, 6])
        func plan(_ count: Int, _ gap: Float, _ clearance: Float = 0, _ bounds: Bounds? = nil,
                  _ exclusions: Int = 0) -> StreetFrontage? {
            StreetFrontage(streetID: 9, strip: bounds ?? strip, front: .negativeZ, count: count,
                           gap: gap, excluding: Array(repeating: strip, count: exclusions), clearance: clearance)
        }
        for n in [Int.min, 0, 257, Int.max] { XCTAssertNil(plan(n, 0)) }
        for gap in [Float.nan, -Float.infinity, -1, 10] { XCTAssertNil(plan(2, gap)) }
        XCTAssertNil(plan(2, 0, .infinity))
        XCTAssertNil(plan(2, 0, 0, Bounds([0, 0], [12, 0])))
        XCTAssertNil(plan(16, 0, 0, Bounds([1e8, 0], [1e8 + 16, 1])))
        XCTAssertNil(plan(1, 0, 0, nil, 4097))
        XCTAssertNil(plan(256, 0, 0, nil, 257))
        XCTAssertEqual(plan(256, 0)?.lots.count, 256)
        XCTAssertEqual(plan(2, 1)?.lots.count, 2)
    }
}
