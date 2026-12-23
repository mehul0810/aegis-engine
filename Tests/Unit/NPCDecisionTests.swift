import AegisCore
import XCTest

final class NPCDecisionTests: XCTestCase {
    func testFieldOfViewEndpointsPreserveObservedKnowledge() throws {
        func observe(cosine: Double, facing: SIMD2<Double>, target: NPCDecision.Cell,
                     clear: Bool = true) throws -> (NPCDecision.Result, NPCDecision.Knowledge) {
            var mind = try XCTUnwrap(NPCDecision(memoryCapacity: 1, memoryTicks: 10, sightRadius: 8,
                                                 cosHalfFOV: cosine))
            let result = try mind.advance(tick: 1, observer: .zero, facing: facing,
                stimuli: [.init(id: 7, cell: target, visible: true, hearingRadius: 0, strength: 1)],
                grid: nil, routeExpansionBudget: 0, hasLineOfSight: { _, _ in clear }, utility: { _, _ in 1 })
            return (result, try XCTUnwrap(mind.knowledge(in: 1)))
        }
        for (cosine, facing, target) in [(-1.0, SIMD2<Double>(1, 5), NPCDecision.Cell(-1, -5)),
                                          (1.0, SIMD2<Double>(1, 1), NPCDecision.Cell(1, 1))] {
            let (result, saved) = try observe(cosine: cosine, facing: facing, target: target)
            XCTAssertEqual(result.attention?.id, 7)
            var restored = try XCTUnwrap(NPCDecision(resuming: saved, in: 1, through: 1,
                                                       sightRadius: 8, cosHalfFOV: cosine))
            XCTAssertEqual(try restored.advance(tick: 2, observer: .zero, facing: facing, stimuli: [],
                grid: nil, routeExpansionBudget: 0, hasLineOfSight: { _, _ in true }, utility: { _, _ in 1 }).attention?.id, 7)
        }
        XCTAssertNil(try observe(cosine: 1, facing: [1, 1], target: [1, 2]).0.attention)
        XCTAssertNil(try observe(cosine: 1, facing: [0.47, 0.47.nextDown], target: [5, 5]).0.attention)
        XCTAssertNil(try observe(cosine: 1, facing: [1, 1], target: [-1, -1]).0.attention)
        XCTAssertNil(try observe(cosine: -1, facing: [1, 5], target: [-1, -5], clear: false).0.attention)
    }
    func testKnowledgeDoesNotRetainOversizedObservationStorage() throws {
        var items = [NPCDecision.Memory]()
        items.reserveCapacity(65_536)
        items.append(.init(id: 1, cell: .zero, sense: .sight, observedAt: 1, strength: 1))
        let saved = try XCTUnwrap(NPCDecision.Knowledge(space: 1, tick: 1, capacity: 1,
                                                       memoryTicks: 1, observations: items))
        XCTAssertEqual(saved.observations, items)
        XCTAssertLessThanOrEqual(saved.observations.capacity, 64)
    }

    func testSweptFootprintDetoursSymmetricallyAndInvalidatesCachedRoute() throws {
        typealias Cell = NPCDecision.Cell
        for rotated in [false, true] {
            func cell(_ x: Int, _ z: Int) -> Cell { rotated ? [z, x] : [x, z] }
            let wall = rotated ? Bounds([0.25, 0.5], [0.5, 0.5]) : Bounds([0.5, 0.25], [0.5, 0.5])
            func grid(_ revision: UInt64, _ radius: Float, blockers: [Cell] = []) throws -> NPCNavigationGrid {
                try XCTUnwrap(NPCNavigationGrid(revision: revision, width: 2, height: 2, origin: .zero,
                    spacing: 1, clearance: radius, obstacles: [wall], blockers: blockers))
            }
            let clear = try grid(1, Float(0.25).nextDown)
            let touching = try grid(2, 0.25)
            let closed = try grid(3, 0.25, blockers: [cell(1, 1)])
            let detour = [cell(0, 0), cell(0, 1), cell(1, 1), cell(1, 0)]
            for path in [detour, Array(detour.reversed())] {
                var mind = try XCTUnwrap(NPCDecision(memoryCapacity: 1, memoryTicks: 8, sightRadius: 3, cosHalfFOV: 0))
                let cue = NPCDecision.Stimulus(id: 1, cell: path[3], visible: false, hearingRadius: 2, strength: 1)
                func step(_ tick: UInt64, _ map: NPCNavigationGrid, _ budget: UInt) throws -> NPCDecision.Route {
                    try mind.advance(tick: tick, observer: path[0], facing: [1, 0], stimuli: tick == 1 ? [cue] : [],
                        grid: map, routeExpansionBudget: budget, hasLineOfSight: { _, _ in false },
                        utility: { _, _ in 1 }).route
                }
                XCTAssertEqual(try step(1, clear, 1), .path([path[0], path[3]]))
                XCTAssertEqual(try step(2, touching, 1), .deferred)
                XCTAssertEqual(try step(3, touching, 2), .path(path))
                XCTAssertEqual(try step(4, closed, 4), .unreachable)
                XCTAssertEqual(try step(5, clear, 1), .path([path[0], path[3]]))
            }
        }
    }

    func testGeometryAdmissionAndBlockedPortals() throws {
        let point = Bounds(.zero, .zero)
        func grid(_ width: Int = 2, x: Float = 0, spacing: Float = 1, clearance: Float = 0,
                  count: Int = 1) -> NPCNavigationGrid? {
            NPCNavigationGrid(revision: 1, width: width, height: 1, origin: [x, 0], spacing: spacing,
                clearance: clearance, obstacles: Array(repeating: point, count: count), blockers: [])
        }
        XCTAssertNil(grid(.max))
        XCTAssertNil(grid(x: .nan))
        XCTAssertNil(grid(x: 1e20))
        XCTAssertNil(grid(3, spacing: .greatestFiniteMagnitude))
        XCTAssertNil(grid(spacing: 0))
        XCTAssertNil(grid(clearance: -1))
        XCTAssertNil(grid(clearance: .infinity))
        XCTAssertNil(grid(count: 257))
        let admitted = try XCTUnwrap(grid(4096, count: 256))
        let seam = WorldSectorSeam(id: 1, neighborSectorID: 2)
        XCTAssertNil(SectorWalkability(grid: admitted, portals: [seam: .zero]))
        XCTAssertNotNil(SectorWalkability(grid: admitted, portals: [seam: [4095, 0]]))
    }

    func testDormantKnowledgeExpiresAndNeverRestoresCachedRoutes() throws {
        var mind = try XCTUnwrap(NPCDecision(memoryCapacity: 2, memoryTicks: 5, sightRadius: 3, cosHalfFOV: 0))
        XCTAssertNil(mind.knowledge(in: 9))
        let grid = try XCTUnwrap(NPCNavigationGrid(revision: 1, width: 3, height: 1,
            walkable: [true, true, true], blockers: []))
        let stimuli = [3, 1, 2].map { NPCDecision.Stimulus(id: UInt64($0), cell: [2, 0],
            visible: true, hearingRadius: 0, strength: 1) }
        func choose(_ actor: inout NPCDecision, _ tick: UInt64, _ budget: UInt) throws -> NPCDecision.Result {
            try actor.advance(tick: tick, observer: .zero, facing: [1, 0], stimuli: tick == 1 ? stimuli : [],
                grid: grid, routeExpansionBudget: budget, hasLineOfSight: { _, _ in true }, utility: { _, _ in 1 })
        }
        let first = try choose(&mind, 1, 3)
        XCTAssertEqual(first.route, .path([[0, 0], [1, 0], [2, 0]]))
        XCTAssertEqual(first.attention?.id, 2)
        let state = try XCTUnwrap(mind.knowledge(in: 9))
        XCTAssertEqual(state.observations.map(\.id), [2, 3])
        func resume(_ space: UInt64, _ tick: UInt64) -> NPCDecision? {
            NPCDecision(resuming: state, in: space, through: tick, sightRadius: 3, cosHalfFOV: 0)
        }
        XCTAssertNil(resume(10, 5))
        XCTAssertNil(resume(9, 0))
        var restored = try XCTUnwrap(resume(9, 4))
        XCTAssertThrowsError(try choose(&restored, 4, 1))
        XCTAssertEqual(try choose(&restored, 5, 0).route, .deferred)
        XCTAssertEqual(try choose(&restored, 6, 3), try choose(&mind, 6, 3))
        XCTAssertEqual(try choose(&restored, 7, 3).route, .idle)
        XCTAssertEqual(resume(9, .max)?.knowledge(in: 9)?.observations, [])
    }

    func testKnowledgeRejectsInvalidOrAmbiguousObservations() throws {
        func record(_ id: UInt64, tick: UInt64 = 5, strength: Double = 1) -> NPCDecision.Memory {
            .init(id: id, cell: .zero, sense: .hearing, observedAt: tick, strength: strength)
        }
        func state(_ records: [NPCDecision.Memory]) -> NPCDecision.Knowledge? {
            .init(space: 1, tick: 6, capacity: 2, memoryTicks: 4, observations: records)
        }
        XCTAssertNil(state([record(1), record(1)]))
        XCTAssertNil(state([record(2), record(1)]))
        XCTAssertNil(state([record(1), record(2), record(3)]))
        XCTAssertNil(state([record(1, tick: 1)]))
        XCTAssertNil(state([record(1, tick: 7)]))
        XCTAssertNil(state([record(1, strength: .nan)]))
        XCTAssertNotNil(state([record(0, tick: 2), record(.max)]))
    }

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
