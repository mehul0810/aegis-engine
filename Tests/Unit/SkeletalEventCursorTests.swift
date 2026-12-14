import AegisCore
import XCTest

final class SkeletalEventCursorTests: XCTestCase {
    typealias Marker = SkeletalEventCursor.Marker
    let track = [Marker(tick: 2, id: 1), Marker(tick: 4, id: 1), Marker(tick: 4, id: 2)]

    func testBoundaryAndCatchUpDoNotRepeatDuringRollbackOrSeek() throws {
        var cursor = try XCTUnwrap(SkeletalEventCursor(markers: track, duration: 4, looping: true, maximumDeliveries: 6))
        XCTAssertEqual(cursor.advance(through: 8), track + track.map { Marker(tick: $0.tick + 4, id: $0.id) })
        cursor.seek(to: 3)
        XCTAssertEqual(cursor.advance(through: 3), [])
        XCTAssertEqual(cursor.advance(through: 8), [])
        cursor.seek(to: 12)
        XCTAssertEqual(cursor.advance(through: 14), [Marker(tick: 14, id: 1)])
        cursor.reset()
        XCTAssertEqual(cursor.advance(through: 4), track)
    }

    func testExcessWorkRejectsWholeIntervalAndRecoversNearIntegerLimit() throws {
        var cursor = try XCTUnwrap(SkeletalEventCursor(markers: track, duration: 4, looping: true, maximumDeliveries: 2))
        XCTAssertNil(cursor.advance(through: .max))
        XCTAssertEqual(cursor.consumedThrough, 0)
        XCTAssertEqual(cursor.advance(through: 2), [track[0]])
        XCTAssertEqual(cursor.advance(through: 4), Array(track.suffix(2)))
        cursor.seek(to: UInt64.max - 3)
        XCTAssertEqual(cursor.advance(through: .max), [Marker(tick: UInt64.max - 1, id: 1)])
        var extreme = try XCTUnwrap(SkeletalEventCursor(markers: [Marker(tick: .max, id: 0)],
                                                         duration: .max, looping: true, maximumDeliveries: 1))
        XCTAssertEqual(extreme.advance(through: .max), [Marker(tick: .max, id: 0)])
    }

    func testInteractionReplayAcrossLoopRollbackAndInterruptedDelivery() throws {
        // Accepted effects from the rig course, independent of render cadence.
        let ticks: [UInt64] = [62, 94, 126, 158, 190, 222, 278, 310, 370, 416, 461, 512, 544]
        let ids: [UInt32] = [1, 2, 1, 2, 1, 2, 1, 2, 3, 4, 5, 1, 2]
        let cycle = zip(ticks, ids).map { Marker(tick: $0, id: $1) }
        var cursor = try XCTUnwrap(SkeletalEventCursor(markers: cycle, duration: 576,
                                                       looping: true, maximumDeliveries: 16))
        XCTAssertNil(cursor.advance(through: 1152))
        XCTAssertEqual(cursor.consumedThrough, 0)
        var effects = try XCTUnwrap(cursor.advance(through: 461))
        cursor.seek(to: 360)
        for tick: UInt64 in [369, 370, 416, 461, 461, 576, 638, 1152] {
            effects += try XCTUnwrap(cursor.advance(through: tick))
        }
        XCTAssertEqual(effects, cycle + cycle.map { Marker(tick: $0.tick + 576, id: $0.id) })
        cursor.reset()
        cursor.seek(to: 416)
        XCTAssertEqual(cursor.advance(through: 461), [Marker(tick: 461, id: 5)])
    }

    func testAdmissionAndOneShot() throws {
        for invalid in [[], [track[0], track[0]], Array(track.reversed()), [Marker(tick: 0, id: 0)],
                        [Marker(tick: 5, id: 0)], Array(repeating: track[0], count: 4097)] {
            XCTAssertNil(SkeletalEventCursor(markers: invalid, duration: 4, looping: false, maximumDeliveries: 6))
        }
        for limit in [0, 1, 4097] {
            XCTAssertNil(SkeletalEventCursor(markers: track, duration: 4, looping: false, maximumDeliveries: limit))
        }
        var cursor = try XCTUnwrap(SkeletalEventCursor(markers: track, duration: 4, looping: false, maximumDeliveries: 3))
        XCTAssertEqual(cursor.advance(through: 5), track)
        XCTAssertEqual(cursor.advance(through: .max), [])
    }
}
