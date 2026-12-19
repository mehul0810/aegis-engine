import AegisCore
import XCTest

final class PopulationTests: XCTestCase {
    typealias Member = PopulationRoster.Member

    func testSimultaneousCellHandoffAndBoundedRepopulation() throws {
        var roster = try PopulationRoster(capacity: 2, maximumPerCell: 1, maximumChanges: 2)
        try roster.apply(tick: 0, spawning: [.init(id: 20, cell: .max), .init(id: 10, cell: 0)])
        let swap = [Member(id: 20, cell: 0), Member(id: 10, cell: .max)]
        var replay = roster
        try roster.apply(tick: 1, moving: swap)
        try replay.apply(tick: 1, moving: swap.reversed())
        XCTAssertEqual(roster.members, replay.members)
        XCTAssertEqual(roster.members, [Member(id: 10, cell: .max), Member(id: 20, cell: 0)])
        try roster.apply(tick: 2, spawning: [.init(id: 30, cell: 0)], despawning: [20])
        XCTAssertNil(roster.cell(of: 20))
        XCTAssertEqual(roster.count(in: 0), 1)
        XCTAssertEqual(roster.cell(of: 30), 0)
        try roster.apply(tick: 3, despawning: [10, 30])
        XCTAssertEqual(roster.count(in: .max), 0)
        XCTAssertEqual(roster.count(in: 0), 0)
        XCTAssertTrue(roster.members.isEmpty)
    }

    func testRejectedBatchPreservesMembershipDensityAndTick() throws {
        XCTAssertThrowsError(try PopulationRoster(capacity: 4097, maximumPerCell: 1, maximumChanges: 1))
        var roster = try PopulationRoster(capacity: 2, maximumPerCell: 1, maximumChanges: 2)
        try roster.apply(tick: 1, spawning: [.init(id: 1, cell: 5), .init(id: 2, cell: 6)])
        let prior = roster.members
        XCTAssertThrowsError(try roster.apply(tick: 1))
        XCTAssertThrowsError(try roster.apply(tick: 2, despawning: [1, 2, 3])) {
            XCTAssertEqual($0 as? PopulationRoster.Failure, .changeLimit)
        }
        XCTAssertThrowsError(try roster.apply(tick: 2, spawning: [.init(id: 3, cell: 7)])) {
            XCTAssertEqual($0 as? PopulationRoster.Failure, .capacity)
        }
        XCTAssertThrowsError(try roster.apply(tick: 2, moving: [.init(id: 2, cell: 5)])) {
            XCTAssertEqual($0 as? PopulationRoster.Failure, .density)
        }
        XCTAssertThrowsError(try roster.apply(tick: 2, moving: [.init(id: 2, cell: 7)], despawning: [2]))
        XCTAssertThrowsError(try roster.apply(tick: 2, spawning: [.init(id: 1, cell: 9)], despawning: [1]))
        XCTAssertThrowsError(try roster.apply(tick: 2, despawning: [1, 8]))
        XCTAssertEqual(roster.members, prior)
        XCTAssertEqual(roster.count(in: 5), 1)
        XCTAssertEqual(roster.count(in: 6), 1)
        try roster.apply(tick: 2, moving: [.init(id: 2, cell: 5)], despawning: [1])
        XCTAssertEqual(roster.members, [.init(id: 2, cell: 5)])
    }

    func testRoutineResumesCurrentPhaseAfterShelterAndDanger() throws {
        let routine = try PopulationRoutine(period: 24, entries: [
            .init(start: 0, action: 1), .init(start: 8, action: 2), .init(start: 16, action: 3)])
        let rain = PopulationRoutine.Interruption(action: 4, priority: 1, start: 7, end: 17)
        let danger = PopulationRoutine.Interruption(action: 5, priority: 2, start: 9, end: 13)
        let tied = PopulationRoutine.Interruption(action: 6, priority: 2, start: 9, end: 13)
        let ticks: [UInt64] = [6, 7, 8, 9, 12, 13, 16, 17, 24, 32, .max]
        let expected: [UInt64] = [1, 4, 4, 5, 5, 4, 4, 3, 1, 2, 2]
        for events in [[rain, danger, tied], [tied, danger, rain]] {
            XCTAssertEqual(try ticks.map { try routine.action(at: $0, interruptions: events) }, expected)
        }
    }

    func testInvalidWindowsAndScheduleRejectBeforeSelection() throws {
        let start = PopulationRoutine.Entry(start: 0, action: 1)
        let end = PopulationRoutine.Entry(start: 4, action: 2)
        for entries: [PopulationRoutine.Entry] in [[], [end], [start, start], [start, end], Array(repeating: start, count: 65)] {
            XCTAssertThrowsError(try PopulationRoutine(period: 4, entries: entries))
        }
        let routine = try PopulationRoutine(period: 1, entries: [start])
        let valid = PopulationRoutine.Interruption(action: 2, priority: 1, start: 0, end: 1)
        XCTAssertThrowsError(try routine.action(at: 0, interruptions: Array(repeating: valid, count: 17)))
        XCTAssertThrowsError(try routine.action(at: 0, interruptions: [
            valid, .init(action: 3, priority: 0, start: 2, end: 2)]))
        XCTAssertEqual(try routine.action(at: 0, interruptions: [valid]), 2)
    }
}
