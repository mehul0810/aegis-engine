import AegisCore
import XCTest

final class NPCActionPlannerTests: XCTestCase {
    typealias Planner = NPCActionPlanner

    func testShortestPlanAndStableTieBreakAfterInterruption() throws {
        let actions: [Planner.Action] = [
            .init(id: 4, requires: 1, adds: 2),
            .init(id: 3, requires: 2, adds: 8),
            .init(id: 2, requires: 1, adds: 4),
            .init(id: 5, requires: 4, adds: 8),
            .init(id: 1, requires: 1, adds: 16, removes: 1),
            .init(id: 6, requires: 16, adds: 1, removes: 16)
        ]
        for order in [actions, Array(actions.reversed())] {
            let planner = try XCTUnwrap(Planner(actions: order, maximumStates: 32))
            XCTAssertEqual(planner.plan(known: 1, goal: 8), .plan([2, 5]))
            XCTAssertEqual(planner.plan(known: 2, goal: 8), .plan([3]))
            XCTAssertEqual(planner.plan(known: 16, goal: 8), .plan([6, 2, 5]))
            XCTAssertEqual(planner.plan(known: 8, goal: 8), .plan([]))
            XCTAssertEqual(planner.plan(known: 0, goal: 8), .unreachable)
        }
    }

    func testConsumedFactsAndCyclesCannotInventAConsequence() throws {
        let planner = try XCTUnwrap(Planner(actions: [
            .init(id: 0, requires: 1, adds: 2, removes: 1),
            .init(id: .max, requires: 2, adds: 1, removes: 2),
            .init(id: 3, requires: 3, adds: 4)
        ], maximumStates: 2))
        XCTAssertEqual(planner.plan(known: 1, goal: 4), .unreachable)
        XCTAssertEqual(planner.plan(known: 1, goal: 2), .plan([0]))
        XCTAssertEqual(planner.plan(known: 3, goal: 0), .plan([]))
    }

    func testBoundedSearchNeverPresentsPartialPlanAsSuccess() throws {
        let actions = (0..<32).map { Planner.Action(id: UInt64($0), requires: 0, adds: 1 << $0) }
        let planner = try XCTUnwrap(Planner(actions: actions, maximumStates: 256))
        XCTAssertEqual(planner.plan(known: 0, goal: .max), .budgetExhausted)
        XCTAssertEqual(planner.plan(known: 0, goal: 3), .plan([0, 1]))
        XCTAssertNil(Planner(actions: actions, maximumStates: 257))
        XCTAssertNil(Planner(actions: actions, maximumStates: 0))
        XCTAssertNil(Planner(actions: [], maximumStates: 1))
        XCTAssertNil(Planner(actions: actions + [.init(id: 32, requires: 0, adds: 1)], maximumStates: 2))
        XCTAssertNil(Planner(actions: [actions[0], actions[0]], maximumStates: 2))
        XCTAssertNil(Planner(actions: [.init(id: 1, requires: 0, adds: 0)], maximumStates: 2))
        XCTAssertNil(Planner(actions: [.init(id: 1, requires: 0, adds: 3, removes: 2)], maximumStates: 2))
    }
}
