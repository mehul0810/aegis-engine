import AegisCore
import XCTest

final class IntersectionControlTests: XCTestCase {
    typealias Control = IntersectionControl
    typealias Request = Control.Request

    private func junction(capacity: Int = 75) throws -> Control {
        try Control(movements: [
            .init(id: 1, kind: .lane, zones: 1, priority: 2),
            .init(id: 2, kind: .lane, zones: 2, priority: 2),
            .init(id: 3, kind: .crossing, zones: 3),
            .init(id: 4, kind: .crossing, zones: 4)
        ], capacity: capacity, maximumWaitTicks: 2)
    }

    func testOlderCrossingReservesBothZonesWhileVehicleClears() throws {
        var control = try junction()
        let first = try control.advance(tick: 0, green: [1, 3], arrivals: [
            .init(agent: 1, movement: 3), .init(agent: 2, movement: 1)])
        XCTAssertEqual(first.admitted.map(\.agent), [2])
        let blocked = try control.advance(tick: 2, green: [2, 3, 4], arrivals: [
            .init(agent: 3, movement: 2), .init(agent: 4, movement: 4)])
        XCTAssertEqual(blocked.active.map(\.agent), [2, 4])
        XCTAssertEqual(blocked.waiting, [1, 3])
        XCTAssertEqual(blocked.overdue, [1])
        let handoff = try control.advance(tick: 3, green: [2, 3], cleared: first.admitted)
        XCTAssertEqual(handoff.active.map(\.agent), [4, 1])
        XCTAssertEqual(handoff.waiting, [3])
        let next = try control.advance(tick: 4, green: [2], cleared: handoff.active)
        XCTAssertEqual(next.admitted.map(\.agent), [3])
    }

    func testObstructionAndRedDoNotReserveOrRevoke() throws {
        var control = try junction()
        let first = try control.advance(tick: 1, green: [], arrivals: [.init(agent: 1, movement: 3)])
        XCTAssertEqual(first.waiting, [1])
        let next = try control.advance(tick: 2, green: [2, 3], obstructedZones: 1,
                                       arrivals: [.init(agent: 2, movement: 2)])
        XCTAssertEqual(next.admitted.map(\.agent), [2])
        let red = try control.advance(tick: 3, green: [], obstructedZones: 2)
        XCTAssertEqual(red.active, next.active)
        XCTAssertEqual(red.overdue, [1])
        XCTAssertEqual(try control.advance(tick: 4, green: [3], cleared: next.active).admitted.map(\.agent), [1])
    }

    func testMalformedBatchesAndStaleClearanceLeaveStateIntact() throws {
        XCTAssertThrowsError(try Control(movements: [.init(id: 1, kind: .lane, zones: 0)],
                                         capacity: 1, maximumWaitTicks: 1))
        XCTAssertThrowsError(try Control(movements: [.init(id: 1, kind: .lane, zones: 1),
                                                     .init(id: 1, kind: .lane, zones: 2)],
                                         capacity: 1, maximumWaitTicks: 1))
        var control = try junction(capacity: 2)
        var foreign = try junction()
        let request = Request(agent: 7, movement: 1)
        let other = try foreign.advance(tick: 0, green: [1], arrivals: [request])
        let first = try control.advance(tick: 0, green: [1], arrivals: [request])
        XCTAssertThrowsError(try control.advance(tick: 0, green: []))
        XCTAssertThrowsError(try control.advance(tick: 1, green: [1, 1]))
        XCTAssertThrowsError(try control.advance(tick: 1, green: [5]))
        XCTAssertThrowsError(try control.advance(tick: 1, green: [], obstructedZones: 8))
        XCTAssertThrowsError(try control.advance(tick: 1, green: [], cleared: other.active))
        XCTAssertThrowsError(try control.advance(tick: 1, green: [], cancelled: [7]))
        XCTAssertThrowsError(try control.advance(tick: 1, green: [], arrivals: [request]))
        XCTAssertThrowsError(try control.advance(tick: 1, green: [], arrivals: [
            .init(agent: 8, movement: 2), .init(agent: 9, movement: 2)]))
        XCTAssertThrowsError(try control.advance(tick: 1, green: [], arrivals: [
            .init(agent: 8, movement: 9)], cleared: first.active))
        let queued = try control.advance(tick: 1, green: [], arrivals: [.init(agent: 8, movement: 2)])
        XCTAssertEqual(queued.active, first.active)
        let empty = try control.advance(tick: 2, green: [], cleared: first.active, cancelled: [8])
        XCTAssertTrue(empty.waiting.isEmpty && empty.active.isEmpty)
        let second = try control.advance(tick: 3, green: [1], arrivals: [request])
        XCTAssertThrowsError(try control.advance(tick: 4, green: [], cleared: first.active))
        XCTAssertEqual(try control.advance(tick: 4, green: []).active, second.active)
    }

    func testSeventyFiveAgentsDrainWithoutConflictOrStarvationAcrossSignalCycle() throws {
        let arrivals = (1...75).map { Request(agent: UInt64($0), movement: $0 <= 50 ? 3 : 1) }
        func replay(_ requests: [Request]) throws -> [ReplayStateCheckpoint] {
            var control = try junction()
            var occupied: [Control.Permit] = []
            var trace: [ReplayStateCheckpoint] = []
            for tick in 1...76 {
                let result = try control.advance(tick: UInt64(tick), green: tick % 3 == 0 ? [1] : [3],
                    obstructedZones: tick == 1 ? 1 : 0, arrivals: tick == 1 ? requests : [], cleared: occupied)
                occupied = result.active
                XCTAssertLessThanOrEqual(occupied.count, 1)
                if let permit = occupied.first {
                    trace.append(.init(tick: UInt32(tick), subsystem: "junction", value: Int64(permit.agent)))
                }
            }
            let end = try control.advance(tick: 77, green: [], cleared: occupied)
            XCTAssertTrue(end.waiting.isEmpty && end.active.isEmpty)
            XCTAssertEqual(trace.count, 75)
            XCTAssertEqual(Set(trace.map(\.value)), Set((1...75).map { Int64($0) }))
            return trace
        }
        let expected = try replay(arrivals)
        XCTAssertEqual(try ReplayCheckpointComparator.compare(expected: expected, actual: replay(arrivals.reversed())),
                       .matched(checkpointCount: 75))
    }
}
