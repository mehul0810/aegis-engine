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

    private func clear(_ permit: Control.Permit) throws -> Control.ExitSample {
        let plane = try XCTUnwrap(Control.ExitPlane(movement: permit.movement, point: .zero, outward: [1, 0]))
        return try .init(permit: permit, exit: plane, center: [2, 0], forward: [1, 0], halfLength: 1, halfWidth: 0.5)
    }

    func testLinkRestoresReservationAtEveryStageWithoutReplayingEvents() throws {
        func pair() throws -> Control.Link {
            try .init(upstream: junction(), departure: 1, downstream: junction(), receiving: 2)
        }
        let cars = [Request(agent: 8, movement: 1), Request(agent: 9, movement: 1)]
        let receiving = Request(agent: 8, movement: 2)
        var link = try pair()
        let go = Control.Link.Input(green: [1])
        let stop = Control.Link.Input(green: [])
        let start = try link.advance(tick: 1, upstream: .init(green: [1], arrivals: cars), downstream: stop)
        let original = try XCTUnwrap(start.upstream.active.first)
        func restart(_ tick: UInt64, _ first: Control.Link.Roster, _ last: Control.Link.Roster) throws -> Control.Link.Report {
            let data = try link.checkpoint(linkID: 71, tick: tick)
            var fresh = try pair()
            if tick == 4 || tick == 5 {
                let impossible = data.dropLast(8) + Data(repeating: 0, count: 8)
                XCTAssertThrowsError(try fresh.restoreCheckpoint(impossible, linkID: 71, tick: tick,
                                                                upstream: first, downstream: last))
            }
            let restored = try fresh.restoreCheckpoint((Data([0]) + data).dropFirst(), linkID: 71, tick: tick,
                                                       upstream: first, downstream: last)
            XCTAssertEqual(try fresh.checkpoint(linkID: 71, tick: tick), data)
            XCTAssertTrue(restored.upstream.admitted.isEmpty && restored.downstream.admitted.isEmpty)
            XCTAssertNil(restored.transferred)
            XCTAssertEqual(restored.reservedBy, 8)
            XCTAssertThrowsError(try fresh.restoreCheckpoint(data, linkID: 71, tick: tick, upstream: first, downstream: last))
            link = fresh
            return restored
        }
        let approaching = try restart(1, .init(occupied: [cars[0]], waiting: [cars[1]]), .init())
        let renewed = try XCTUnwrap(approaching.upstream.active.first)
        XCTAssertNotEqual(original, renewed)
        XCTAssertThrowsError(try link.advance(tick: 2, upstream: .init(green: [1], checking: [clear(original)]), downstream: stop))
        let moved = try link.advance(tick: 2, upstream: .init(green: [1], checking: [clear(renewed)]), downstream: stop)
        XCTAssertEqual(moved.transferred, 8)
        _ = try link.advance(tick: 4, upstream: go, downstream: stop)
        let waiting = Control.Link.Roster(waiting: [cars[1]])
        let queued = try restart(4, waiting, .init(waiting: [receiving]))
        XCTAssertEqual(queued.upstream.overdue, [9])
        XCTAssertEqual(queued.downstream.overdue, [8])
        let moving = try link.advance(tick: 5, upstream: go, downstream: .init(green: [2]))
        let occupied = try restart(5, waiting, .init(occupied: [receiving]))
        let old = try XCTUnwrap(moving.downstream.active.first)
        let current = try XCTUnwrap(occupied.downstream.active.first)
        XCTAssertEqual(current.tick, 5)
        XCTAssertThrowsError(try link.advance(tick: 6, upstream: go, downstream: .init(green: [], checking: [clear(old)])))
        let done = try link.advance(tick: 6, upstream: go, downstream: .init(green: [], checking: [clear(current)]))
        XCTAssertNil(done.reservedBy)
        XCTAssertEqual(try link.advance(tick: 7, upstream: go, downstream: stop).reservedBy, 9)
    }

    func testLinkRejectsMixedRecordsBeforePublishingEitherGate() throws {
        var empty = try Control.Link(upstream: junction(), departure: 1, downstream: junction(capacity: 2), receiving: 2)
        let source = Request(agent: 1, movement: 1)
        let receiver = Request(agent: 2, movement: 2)
        var valid = empty
        _ = try valid.advance(tick: 5, upstream: .init(green: [1], arrivals: [source]), downstream: .init(green: []))
        let bytes = try valid.checkpoint(linkID: 72, tick: 5)
        let first = Control.Link.Roster(occupied: [source])
        func restore(_ data: Data, _ last: [Request] = []) throws -> Control.Link.Report {
            try empty.restoreCheckpoint(data, linkID: 72, tick: 5, upstream: first, downstream: .init(waiting: last))
        }
        for length in 0..<bytes.count { XCTAssertThrowsError(try restore(bytes.prefix(length))) }
        XCTAssertThrowsError(try restore(bytes + Data([0])))
        XCTAssertThrowsError(try restore(valid.checkpoint(linkID: 73, tick: 5)))
        XCTAssertThrowsError(try restore(bytes, [receiver, receiver, receiver]))
        // Each replacement gate is independently valid. The combination must fail.
        func mixed(_ queue: [Request], tick: UInt64 = 5) throws -> Data {
            var target = try junction(capacity: 2)
            _ = try target.advance(tick: tick, green: [], arrivals: queue)
            var original = try junction(capacity: 2)
            _ = try original.advance(tick: 5, green: [])
            let size = try original.checkpoint(junctionID: 1, tick: 5).count
            return try bytes.dropLast(size) + target.checkpoint(junctionID: 1, tick: tick)
        }
        XCTAssertThrowsError(try restore(mixed([], tick: 4)))
        let duplicate = [Request(agent: 1, movement: 3)]
        let full = [Request(agent: 3, movement: 3), Request(agent: 4, movement: 3)]
        for bad in [duplicate, [receiver], full] {
            let wrong = try mixed(bad)
            XCTAssertThrowsError(try restore(wrong, bad)) { XCTAssertEqual($0 as? Control.Failure, .invalidRequest) }
        }
        XCTAssertEqual(try restore(bytes).reservedBy, 1)
    }

    func testLinkRejectsInvalidTopologyAndIsolatesReusedTemplates() throws {
        var source = try junction()
        let target = try junction()
        func connect() throws -> Control.Link {
            try .init(upstream: source, departure: 1, downstream: target, receiving: 2)
        }
        XCTAssertThrowsError(try Control.Link(upstream: source, departure: 1, downstream: source, receiving: 1))
        XCTAssertThrowsError(try Control.Link(upstream: source, departure: 3, downstream: target, receiving: 1))
        XCTAssertThrowsError(try Control.Link(upstream: source, departure: 1, downstream: target, receiving: 99))
        var a = try connect()
        var b = try connect()
        _ = try source.advance(tick: 1, green: [])
        XCTAssertThrowsError(try connect())
        let car = Control.Link.Input(green: [1], arrivals: [.init(agent: 7, movement: 1)])
        let stop = Control.Link.Input(green: [])
        let foreign = try XCTUnwrap(a.advance(tick: 1, upstream: car, downstream: stop).upstream.active.first)
        let local = try XCTUnwrap(b.advance(tick: 1, upstream: car, downstream: stop).upstream.active.first)
        XCTAssertThrowsError(try b.advance(tick: 2, upstream: .init(green: [], checking: [clear(foreign)]),
                                           downstream: stop)) { XCTAssertEqual($0 as? Control.Failure, .invalidRelease) }
        let ok = try b.advance(tick: 2, upstream: .init(green: [], checking: [clear(local)]), downstream: stop)
        XCTAssertEqual(ok.transferred, 7)
        XCTAssertEqual(ok.downstream.waiting, [7])
    }

    func testLinkReservesReceivingSlotAndRetriesFailedTransferAtomically() throws {
        var link = try Control.Link(upstream: junction(), departure: 1, downstream: junction(capacity: 2), receiving: 2)
        let first = Control.Link.Input(green: [1], arrivals: [.init(agent: 7, movement: 1), .init(agent: 8, movement: 1)])
        let stop = Control.Link.Input(green: [])
        func inbound(_ id: UInt64, _ movement: UInt64 = 3) -> Control.Link.Input {
            .init(green: [], arrivals: [.init(agent: id, movement: movement)])
        }
        XCTAssertThrowsError(try link.advance(tick: 1, upstream: first, downstream: inbound(8)))
        XCTAssertThrowsError(try link.advance(tick: 1, upstream: first, downstream: inbound(9, 2)))
        XCTAssertThrowsError(try link.advance(tick: 1, upstream: first, downstream: .init(green: [],
            arrivals: [.init(agent: 9, movement: 3), .init(agent: 10, movement: 3)]))) {
            XCTAssertEqual($0 as? Control.Failure, .capacity)
        }
        let start = try link.advance(tick: 1, upstream: first, downstream: inbound(9))
        let exit = try clear(XCTUnwrap(start.upstream.active.first))
        let transfer = Control.Link.Input(green: [1], checking: [exit])
        XCTAssertThrowsError(try link.advance(tick: 2, upstream: .init(green: [1, 1]), downstream: stop))
        XCTAssertThrowsError(try link.advance(tick: 2, upstream: transfer, downstream: .init(green: [99])))
        let queued = try link.advance(tick: 2, upstream: transfer, downstream: stop)
        XCTAssertEqual(queued.downstream.waiting, [9, 7])
        XCTAssertEqual(queued.upstream.waiting, [8])
        XCTAssertEqual(queued.transferred, 7)
        XCTAssertThrowsError(try link.advance(tick: 3, upstream: stop, downstream: .init(green: [], cancelled: [7])))
        XCTAssertThrowsError(try link.advance(tick: 3, upstream: inbound(7), downstream: stop))
        let go = Control.Link.Input(green: [1])
        let entered = try link.advance(tick: 3, upstream: go, downstream: .init(green: [2], cancelled: [9]))
        XCTAssertEqual(entered.reservedBy, 7)
        XCTAssertEqual(entered.upstream.overdue, [8])
        let rear = try clear(XCTUnwrap(entered.downstream.active.first))
        let freed = try link.advance(tick: 4, upstream: go, downstream: .init(green: [2], checking: [rear]))
        XCTAssertNil(freed.reservedBy)
        XCTAssertEqual(freed.upstream.waiting, [8])
        XCTAssertEqual(try link.advance(tick: 5, upstream: go, downstream: stop).reservedBy, 8)
    }

    func testRotatedRearCornerAndMarginBlockOpposingTrafficUntilClear() throws {
        var gate = try junction()
        let start = try gate.advance(tick: 1, green: [1, 3],
            arrivals: [.init(agent: 8, movement: 1), .init(agent: 9, movement: 3)])
        let cart = try XCTUnwrap(start.active.first)
        let plane = try XCTUnwrap(Control.ExitPlane(movement: 1, point: [4, 2], outward: [-5, 0], margin: 0.2))
        func sample(_ x: Double) throws -> Control.ExitSample {
            try .init(permit: cart, exit: plane, center: [x, 2], forward: [-3, 4], halfLength: 2, halfWidth: 0.5)
        }
        // Rearmost corner is 1.2 + 0.4 m east of center. Even tangency must hold.
        for (index, x) in [2.5, 2.3, 2.2].enumerated() {
            let held = try gate.advance(tick: UInt64(index + 2), green: [3], checking: [sample(x)])
            XCTAssertEqual(held.active, [cart])
            XCTAssertEqual(held.waiting, [9])
        }
        let released = try gate.advance(tick: 5, green: [3], checking: [sample(2.199)])
        XCTAssertEqual(released.admitted.map(\.agent), [9])
        XCTAssertEqual(released.active, released.admitted)
    }

    func testBadExitSamplesNeverConsumeTickOrReleaseAnotherOwner() throws {
        var gate = try junction()
        var other = try junction()
        let cars = [Request(agent: 8, movement: 1), Request(agent: 9, movement: 2)]
        let active = try gate.advance(tick: 1, green: [1, 2], arrivals: cars).active
        let stale = try other.advance(tick: 1, green: [1, 2], arrivals: cars).active
        let plane = try XCTUnwrap(Control.ExitPlane(movement: 1, point: .zero, outward: [1, 1]))
        XCTAssertNil(Control.ExitPlane(movement: 1, point: .zero, outward: .zero))
        XCTAssertNil(Control.ExitPlane(movement: 1, point: [.nan, 0], outward: [1, 0]))
        XCTAssertNil(Control.ExitPlane(movement: 1, point: .zero, outward: [1, 0], margin: -1))
        func sample(_ permit: Control.Permit, _ center: SIMD2<Double> = .zero,
                    forward: SIMD2<Double> = [1, 0], width: Double = 1) throws -> Control.ExitSample {
            try .init(permit: permit, exit: plane, center: center, forward: forward, halfLength: 1, halfWidth: width)
        }
        let car = try XCTUnwrap(active.first { $0.movement == 1 })
        let second = try XCTUnwrap(active.first { $0.movement == 2 })
        let foreign = try XCTUnwrap(stale.first { $0.movement == 1 })
        XCTAssertThrowsError(try sample(second))
        XCTAssertThrowsError(try sample(car, [.greatestFiniteMagnitude, .greatestFiniteMagnitude]))
        XCTAssertThrowsError(try sample(car, [.nan, 1]))
        XCTAssertThrowsError(try sample(car, forward: .zero))
        XCTAssertThrowsError(try sample(car, forward: [.infinity, 1]))
        XCTAssertThrowsError(try sample(car, width: 0))
        let clear = try sample(car, [1, 1.001])
        for invalid in [[clear, try sample(car)], [try sample(foreign)]] {
            XCTAssertThrowsError(try gate.advance(tick: 2, green: [], checking: invalid)) {
                XCTAssertEqual($0 as? Control.Failure, .invalidRelease)
            }
        }
        XCTAssertEqual(try gate.advance(tick: 2, green: [], checking: [sample(car, [1, 1])]).active, active)
        XCTAssertEqual(try gate.advance(tick: 3, green: [], checking: [clear]).active, [second])
    }

    func testRestartPreservesOlderWaiterAndReplacesOnlyClearanceAuthority() throws {
        var control = try junction()
        let cars = [Request(agent: 8, movement: 1), Request(agent: 9, movement: 4)]
        let crossing = Request(agent: 7, movement: 3)
        let later = Request(agent: 1, movement: 2)
        let first = try control.advance(tick: 1, green: [1, 4], arrivals: cars)
        _ = try control.advance(tick: 2, green: [3], arrivals: [crossing])
        _ = try control.advance(tick: 3, green: [2, 3], arrivals: [later])
        let bytes = try control.checkpoint(junctionID: 55, tick: 3)
        XCTAssertThrowsError(try control.checkpoint(junctionID: 55, tick: 2))
        var copy = try junction()
        let permits = try copy.restoreCheckpoint((Data([1]) + bytes).dropFirst(), junctionID: 55, tick: 3,
            occupied: cars.reversed(), waiting: [later, crossing])
        XCTAssertEqual(permits.map(\.agent), [8, 9])
        XCTAssertEqual(permits.map(\.tick), [1, 1])
        XCTAssertEqual(try copy.checkpoint(junctionID: 55, tick: 3), bytes)
        XCTAssertThrowsError(try copy.restoreCheckpoint(bytes, junctionID: 55, tick: 3,
            occupied: cars, waiting: [later, crossing]))
        XCTAssertThrowsError(try copy.advance(tick: 3, green: []))
        XCTAssertThrowsError(try copy.advance(tick: 4, green: [2, 3], cleared: first.active))
        let held = try copy.advance(tick: 4, green: [2, 3])
        XCTAssertEqual(held.waiting, [7, 1])
        XCTAssertEqual(held.overdue, [7])
        XCTAssertTrue(held.admitted.isEmpty)
        let next = try copy.advance(tick: 5, green: [2, 3], cleared: permits)
        XCTAssertEqual(next.admitted.map(\.agent), [7])
        XCTAssertEqual(next.overdue, [1])
    }

    func testRejectsCorruptOrMismatchedJunctionAndAllowsRetry() throws {
        var control = try junction()
        let car = Request(agent: 8, movement: 1)
        let queue = [Request(agent: 2, movement: 3), Request(agent: 3, movement: 3)]
        _ = try control.advance(tick: 4, green: [1], arrivals: queue + [car])
        let bytes = try control.checkpoint(junctionID: 7, tick: 4)
        var copy = try junction()
        func restore(_ data: Data) throws -> [Control.Permit] {
            try copy.restoreCheckpoint(data, junctionID: 7, tick: 4, occupied: [car], waiting: queue)
        }
        for length in 0..<bytes.count {
            XCTAssertThrowsError(try restore(bytes.prefix(length)))
        }
        XCTAssertThrowsError(try restore(bytes + Data([0])))
        // Header, tick, counts, unused movement and first permit timestamp.
        for offset in [0, 15, 23, 31, 39, 47, 55, 63, 151, 183] {
            var invalid = bytes
            invalid[offset] ^= 128
            XCTAssertThrowsError(try restore(invalid))
        }
        var wrongOrder = bytes
        wrongOrder.swapAt(191, 215)
        XCTAssertThrowsError(try restore(wrongOrder))
        XCTAssertThrowsError(try copy.restoreCheckpoint(bytes, junctionID: 7, tick: 4,
            occupied: [queue[0]], waiting: [car, queue[1]]))
        XCTAssertThrowsError(try copy.restoreCheckpoint(bytes, junctionID: 7, tick: 4,
            occupied: [car], waiting: [queue[0], queue[0]]))
        // Reclassifying a queued pedestrian as inside would overlap the car.
        var overlap = bytes
        overlap[55] = 2
        overlap[63] = 1
        XCTAssertThrowsError(try copy.restoreCheckpoint(overlap, junctionID: 7, tick: 4,
            occupied: [car, queue[0]], waiting: [queue[1]]))
        XCTAssertEqual(try restore(bytes).map(\.agent), [8])
    }

    func testFullJunctionCheckpointIsBoundedAndCanonical() throws {
        let movements = (0..<64).map { Control.Movement(id: UInt64($0), kind: .lane, zones: 1 << $0) }
        var full = try Control(movements: movements, capacity: 256, maximumWaitTicks: 3)
        let requests = (0..<256).map { Request(agent: UInt64($0), movement: UInt64($0 % 64)) }
        _ = try full.advance(tick: 0, green: movements.map(\.id), arrivals: requests.reversed())
        let data = try full.checkpoint(junctionID: .max, tick: 0)
        XCTAssertEqual(data.count, 7744)
        var copy = try Control(movements: movements.reversed(), capacity: 256, maximumWaitTicks: 3)
        let active = try copy.restoreCheckpoint(data, junctionID: .max, tick: 0,
            occupied: Array(requests.prefix(64)), waiting: Array(requests.dropFirst(64)))
        XCTAssertEqual(active.count, 64)
        XCTAssertEqual(try copy.checkpoint(junctionID: .max, tick: 0), data)
        XCTAssertEqual(try copy.advance(tick: 1, green: movements.map(\.id), cleared: active).admitted.count, 64)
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
