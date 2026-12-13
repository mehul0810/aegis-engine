import AegisCore
import XCTest

final class NPCDecisionTests: XCTestCase {
    func testSmallBudgetMakesProgressAndGridRevisionInvalidatesFrontier() throws {
        var mind = try XCTUnwrap(NPCDecision(memoryCapacity: 1, memoryTicks: 20, sightRadius: 0, cosHalfFOV: 0))
        let goal = NPCDecision.Stimulus(id: 1, cell: [5, 0], visible: false, hearingRadius: 10, strength: 1)
        let grid = try XCTUnwrap(NPCNavigationGrid(revision: 1, width: 6, height: 1,
            walkable: Array(repeating: true, count: 6), blockers: []))
        func advance(_ tick: UInt64, _ g: NPCNavigationGrid?, _ budget: UInt) throws -> NPCDecision.Route {
            try mind.advance(tick: tick, observer: .zero, facing: [1, 0], stimuli: tick == 1 ? [goal] : [],
                grid: g, routeExpansionBudget: budget, hasLineOfSight: { _, _ in false }, utility: { _, _ in 1 }).route
        }
        XCTAssertEqual(try advance(1, grid, 1), .deferred)
        XCTAssertEqual(try advance(2, grid, 1), .deferred)
        let blocked = try XCTUnwrap(NPCNavigationGrid(revision: 2, width: 6, height: 1,
            walkable: Array(repeating: true, count: 6), blockers: [[2, 0]]))
        XCTAssertEqual(try advance(3, blocked, 1), .deferred)
        XCTAssertEqual(try advance(4, blocked, 1), .unreachable)
        XCTAssertEqual(try advance(5, nil, 1), .unavailable)
        XCTAssertEqual(try advance(6, grid, 1), .deferred)
        for tick in 7...9 { XCTAssertEqual(try advance(UInt64(tick), grid, 1), .deferred) }
        XCTAssertEqual(try advance(10, grid, 1), .path((0...5).map { SIMD2($0, 0) }))
    }
    private func runReplay() throws -> [NPCDecision.Result] {
        var agent = try XCTUnwrap(NPCDecision(memoryCapacity: 4, memoryTicks: 3, sightRadius: 8, cosHalfFOV: 0))
        let clear = try XCTUnwrap(NPCNavigationGrid(revision: 1, width: 5, height: 3,
            walkable: Array(repeating: true, count: 15), blockers: []))
        let blocked = try XCTUnwrap(NPCNavigationGrid(revision: 2, width: 5, height: 3,
            walkable: Array(repeating: true, count: 15), blockers: [[2, 1]]))
        let noise = NPCDecision.Stimulus(id: 7, cell: [4, 1], visible: true, hearingRadius: 5, strength: 0.8)
        let observed = NPCDecision.Stimulus(id: 7, cell: [4, 1], visible: true, hearingRadius: 0, strength: 0.8)
        let score: (NPCDecision.Memory, UInt64) -> Double = { $0.strength * (1 - Double($1) / 10) }
        var result: [NPCDecision.Result] = []
        result.append(try agent.advance(tick: 1, observer: [0, 1], facing: [1, 0], stimuli: [noise],
            grid: clear, routeExpansionBudget: 32, hasLineOfSight: { _, _ in false }, utility: score))
        result.append(try agent.advance(tick: 2, observer: [1, 1], facing: [1, 0], stimuli: [observed],
            grid: clear, routeExpansionBudget: 32, hasLineOfSight: { _, _ in true }, utility: score))
        result.append(try agent.advance(tick: 3, observer: [1, 1], facing: [1, 0], stimuli: [observed],
            grid: blocked, routeExpansionBudget: 32, hasLineOfSight: { _, _ in false }, utility: score))
        result.append(try agent.advance(tick: 4, observer: [1, 1], facing: [1, 0], stimuli: [],
            grid: nil, routeExpansionBudget: 32, hasLineOfSight: { _, _ in false }, utility: score))
        result.append(try agent.advance(tick: 6, observer: [1, 1], facing: [1, 0], stimuli: [],
            grid: blocked, routeExpansionBudget: 32, hasLineOfSight: { _, _ in false }, utility: score))
        return result
    }

    func testHearingSightOcclusionMovingBlockerUnloadAndExpiryReplay() throws {
        let trace = try runReplay()
        XCTAssertEqual(trace, try runReplay())
        XCTAssertEqual(trace[0].attention?.sense, .hearing)
        XCTAssertEqual(trace[0].route, .path([[0, 1], [1, 1], [2, 1], [3, 1], [4, 1]]))
        XCTAssertEqual(trace[1].attention?.sense, .sight)
        XCTAssertEqual(trace[2].attention?.observedAt, 2)
        guard case let .path(detour) = trace[2].route else { return XCTFail("Expected detour") }
        XCTAssertEqual(detour.first, [1, 1])
        XCTAssertEqual(detour.last, [4, 1])
        XCTAssertFalse(detour.contains([2, 1]))
        XCTAssertEqual(trace[3].route, .unavailable)
        XCTAssertNil(trace[4].attention)
        XCTAssertEqual(trace[4].route, .idle)
    }

    func testRouteBudgetAndUnreachableDoNotExposeStalePath() throws {
        var agent = try XCTUnwrap(NPCDecision(memoryCapacity: 2, memoryTicks: 5, sightRadius: 8, cosHalfFOV: -1))
        let clear = try XCTUnwrap(NPCNavigationGrid(revision: 1, width: 3, height: 1,
            walkable: [true, true, true], blockers: []))
        let closed = try XCTUnwrap(NPCNavigationGrid(revision: 2, width: 3, height: 1,
            walkable: [true, true, true], blockers: [[1, 0]]))
        let noise = NPCDecision.Stimulus(id: 1, cell: [2, 0], visible: false, hearingRadius: 3, strength: 1)
        func advance(_ tick: UInt64, _ grid: NPCNavigationGrid, _ budget: UInt) throws -> NPCDecision.Result {
            try agent.advance(tick: tick, observer: [0, 0], facing: [1, 0], stimuli: [noise], grid: grid,
                routeExpansionBudget: budget, hasLineOfSight: { _, _ in false }, utility: { _, _ in 1 })
        }
        XCTAssertEqual(try advance(1, clear, 5).route, .path([[0, 0], [1, 0], [2, 0]]))
        XCTAssertEqual(try advance(2, closed, 0).route, .deferred)
        XCTAssertEqual(try advance(3, closed, 5).route, .unreachable)
        XCTAssertEqual(try advance(4, clear, 1).route, .deferred)
        XCTAssertEqual(try advance(5, clear, 5).route, .path([[0, 0], [1, 0], [2, 0]]))
    }

    func testReachableStimulusWinsUntilBarrierOpens() throws {
        var mind = try XCTUnwrap(NPCDecision(memoryCapacity: 4, memoryTicks: 5, sightRadius: 6, cosHalfFOV: 0))
        let stimuli: [NPCDecision.Stimulus] = [
            .init(id: 1, cell: [4, 0], visible: false, hearingRadius: 6, strength: 1),
            .init(id: 2, cell: [1, 0], visible: false, hearingRadius: 6, strength: 0.3)
        ]
        for revision in 1...2 {
            let grid = try XCTUnwrap(NPCNavigationGrid(revision: UInt64(revision), width: 5, height: 1,
                walkable: Array(repeating: true, count: 5), blockers: revision == 1 ? [[2, 0]] : []))
            let result = try mind.advance(tick: UInt64(revision), observer: .zero, facing: [1, 0],
                stimuli: revision == 1 ? stimuli : [], grid: grid, routeExpansionBudget: 5,
                hasLineOfSight: { _, _ in false }, utility: { memory, _ in memory.strength })
            XCTAssertEqual(result.attention?.id, revision == 1 ? 2 : 1)
            guard case let .path(path) = result.route else { return XCTFail("Expected a reachable target") }
            XCTAssertEqual(path.last, result.attention?.cell)
        }
    }

    func testValidationDoesNotConsumeTickAndFOVBoundsSightChecks() throws {
        XCTAssertNil(NPCNavigationGrid(revision: 0, width: 2, height: 2, walkable: [true], blockers: []))
        XCTAssertNil(NPCNavigationGrid(revision: 0, width: 1, height: 1, walkable: [true], blockers: [[0, 0], [0, 0]]))
        var agent = try XCTUnwrap(NPCDecision(memoryCapacity: 2, memoryTicks: 2, sightRadius: 10, cosHalfFOV: 0))
        let front = NPCDecision.Stimulus(id: 1, cell: [1, 0], visible: true, hearingRadius: 0, strength: 1)
        let behind = NPCDecision.Stimulus(id: 2, cell: [-1, 0], visible: true, hearingRadius: 0, strength: 1)
        XCTAssertThrowsError(try agent.advance(tick: 1, observer: .zero, facing: [1, 0], stimuli: [front], grid: nil,
            routeExpansionBudget: 1, hasLineOfSight: { _, _ in true }, utility: { _, _ in .nan }))
        let result = try agent.advance(tick: 1, observer: .zero, facing: [1, 0], stimuli: [behind, front], grid: nil,
            routeExpansionBudget: 1, hasLineOfSight: { _, _ in true }, utility: { _, _ in 1 })
        XCTAssertEqual(result.sightChecks, 1)
        XCTAssertEqual(result.attention?.id, 1)
        XCTAssertEqual(result.route, .unavailable)
        XCTAssertThrowsError(try agent.advance(tick: 1, observer: .zero, facing: [1, 0], stimuli: [], grid: nil,
            routeExpansionBudget: 1, hasLineOfSight: { _, _ in true }, utility: { _, _ in 1 }))
    }
}
