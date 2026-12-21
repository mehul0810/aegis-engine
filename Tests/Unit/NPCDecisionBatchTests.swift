import AegisCore
import XCTest

final class NPCDecisionBatchTests: XCTestCase {
    typealias Actors = [UInt64: NPCDecision]

    private func group(_ count: Int) throws -> Actors {
        let actor = try XCTUnwrap(NPCDecision(memoryCapacity: 1, memoryTicks: 512,
                                               sightRadius: 6, cosHalfFOV: 0))
        return Dictionary(uniqueKeysWithValues: (0..<count).map { (UInt64($0), actor) })
    }

    private func run(_ batch: inout NPCDecisionBatch, _ actors: inout Actors, _ tick: UInt64,
                     searches: Int = 1, expansions: UInt = 1, invalid: UInt64? = nil,
                     revision: UInt64 = 1, goal: (UInt64) -> Int = { _ in 3 },
                     applying: (NPCDecisionBatch.Report) throws -> Void = { _ in }) throws -> NPCDecisionBatch.Report {
        let grid = try XCTUnwrap(NPCNavigationGrid(revision: revision, width: 4, height: 1,
                                                    walkable: [true, true, true, true], blockers: []))
        return try batch.advance(tick: tick, actors: &actors, maximumSearches: searches,
            maximumExpansions: expansions, input: { id in
                let target = NPCDecision.Stimulus(id: 42, cell: [goal(id), 0], visible: true,
                                                   hearingRadius: 0, strength: 1)
                return .init(observer: .zero, facing: [1, 0], stimuli: [target], grid: grid)
            }, hasLineOfSight: { _, _, _ in true }, utility: { id, _, _ in id == invalid ? .nan : 1 },
            applying: applying)
    }

    func testRestartAtSaturationRebuildsMixedPathsAndPreservesFairness() throws {
        var actors = try group(64)
        var batch = NPCDecisionBatch(precheckReachability: true)
        for tick in 1...145 { _ = try run(&batch, &actors, UInt64(tick)) }
        let progress = try batch.progress(actors: actors)
        XCTAssertEqual(progress.lastServed, 16)
        XCTAssertEqual(progress.actors[17].navigation?.pendingExpansions, 2)
        XCTAssertNil(progress.actors[0].navigation?.pendingExpansions)
        let grid = try XCTUnwrap(NPCNavigationGrid(revision: 1, width: 4, height: 1,
            walkable: [true, true, true, true], blockers: []))
        var restored = try actors.mapValues { actor in
            try XCTUnwrap(NPCDecision(resuming: XCTUnwrap(actor.knowledge(in: 2)), in: 2,
                                       through: 145, sightRadius: 6, cosHalfFOV: 0))
        }
        XCTAssertThrowsError(try NPCDecisionBatch(resuming: progress, actors: &restored,
            maximumExpansions: 144, grid: { _ in grid }))
        XCTAssertTrue(try batch.progress(actors: restored).actors.allSatisfy { $0.navigation == nil })
        var resumed = try NPCDecisionBatch(resuming: progress, actors: &restored,
            maximumExpansions: 145, grid: { _ in grid })
        XCTAssertEqual(try resumed.progress(actors: restored), progress)
        XCTAssertThrowsError(try run(&resumed, &restored, 145))
        for tick: UInt64 in 146...193 {
            XCTAssertEqual(try run(&resumed, &restored, tick), try run(&batch, &actors, tick))
        }
        XCTAssertEqual(try run(&resumed, &restored, 194, revision: 2).expansions, 1)
    }

    func testRestartRebuildsTheSameShortestSuffixAfterMovement() throws {
        let grid = try XCTUnwrap(NPCNavigationGrid(revision: 4, width: 3, height: 3,
            walkable: Array(repeating: true, count: 9), blockers: []))
        func step(_ batch: inout NPCDecisionBatch, _ minds: inout Actors,
                  _ tick: UInt64) throws -> NPCDecisionBatch.Report {
            try batch.advance(tick: tick, actors: &minds, maximumSearches: tick == 1 ? 1 : 0,
                maximumExpansions: tick == 1 ? 9 : 0, input: { _ in
                    .init(observer: tick == 1 ? .zero : [1, 0], facing: [1, 0],
                          stimuli: tick == 1 ? [.init(id: 42, cell: [2, 2], visible: true,
                                                       hearingRadius: 0, strength: 1)] : [], grid: grid)
                }, hasLineOfSight: { _, _, _ in true }, utility: { _, _, _ in 1 })
        }
        var minds = try group(1)
        var batch = NPCDecisionBatch()
        _ = try step(&batch, &minds, 1)
        let moved = try step(&batch, &minds, 2)
        XCTAssertEqual(moved.decisions[0]?.route, .path([[1, 0], [2, 0], [2, 1], [2, 2]]))
        let progress = try batch.progress(actors: minds)
        var restored = try minds.mapValues { actor in
            try XCTUnwrap(NPCDecision(resuming: XCTUnwrap(actor.knowledge(in: 1)), in: 1,
                                      through: 2, sightRadius: 6, cosHalfFOV: 0))
        }
        var resumed = try NPCDecisionBatch(resuming: progress, actors: &restored,
            maximumExpansions: 9, grid: { _ in grid })
        XCTAssertEqual(try step(&resumed, &restored, 3), try step(&batch, &minds, 3))
    }

    func testRestartRejectsMixedTicksStaleGridAndImpossibleSearch() throws {
        var actors = try group(2)
        var batch = NPCDecisionBatch()
        _ = try run(&batch, &actors, 1)
        let progress = try batch.progress(actors: actors)
        let grid = try XCTUnwrap(NPCNavigationGrid(revision: 2, width: 4, height: 1,
            walkable: [true, true, true, true], blockers: []))
        XCTAssertThrowsError(try NPCDecisionBatch(resuming: progress, actors: &actors,
            maximumExpansions: 8, grid: { _ in grid }))
        typealias Progress = NPCDecisionBatch.Progress
        XCTAssertNil(Progress(tick: 1, lastServed: 0, precheckReachability: false,
                              actors: progress.actors.reversed()))
        for count: UInt in [0, 3, .max] {
            let invalid = try XCTUnwrap(Progress(tick: 1, lastServed: 0, precheckReachability: false,
                actors: [.init(id: 0, navigation: .init(revision: 2, start: .zero,
                    goal: [3, 0], pendingExpansions: count)), progress.actors[1]]))
            XCTAssertThrowsError(try NPCDecisionBatch(resuming: invalid, actors: &actors,
                maximumExpansions: 8, grid: { _ in grid }))
        }
        XCTAssertEqual(try batch.progress(actors: actors), progress)
        _ = try run(&batch, &actors, 2)
        XCTAssertThrowsError(try NPCDecisionBatch(resuming: progress, actors: &actors,
            maximumExpansions: 8, grid: { _ in grid }))
    }

    func testDisconnectedGroupLeavesSlotForReachableActorAndRecoversFromMemory() throws {
        let open = try XCTUnwrap(NPCNavigationGrid(revision: 1, width: 4, height: 1,
            walkable: [true, true, true, true], blockers: []))
        let closed = try XCTUnwrap(NPCNavigationGrid(revision: 2, width: 4, height: 1,
            walkable: [true, true, true, true], blockers: [[2, 0]]))
        let cue = NPCDecision.Stimulus(id: 42, cell: [3, 0], visible: false, hearingRadius: 4, strength: 1)
        let path = NPCDecision.Route.path([[0,0], [1,0], [2,0], [3,0]])
        var actors = try group(64)
        var batch = NPCDecisionBatch(precheckReachability: true)
        func tick(_ t: UInt64, refusing: Bool = false) throws -> NPCDecisionBatch.Report {
            try batch.advance(tick: t, actors: &actors, maximumSearches: t == 2 ? 0 : 1,
                maximumExpansions: t == 2 ? 0 : 3, input: { id in
                    .init(observer: .zero, facing: [1,0], stimuli: t == 1 ? [cue] : [],
                          grid: t == 3 || (id == 63 && t == 1) ? open : closed)
                }, hasLineOfSight: { _, _, _ in false }, utility: { _, _, _ in 1 },
                applying: { _ in if refusing { throw NPCDecision.Failure.invalidInput } })
        }
        let first = try tick(1)
        XCTAssertEqual(first.searches, 1)
        XCTAssertEqual(first.expansions, 3)
        XCTAssertEqual(first.decisions[63]?.route, path)
        for id in UInt64(0)..<63 { XCTAssertEqual(first.decisions[id]?.route, .unreachable) }
        let blocked = try tick(2)
        XCTAssertEqual(blocked.searches, 0)
        XCTAssertEqual(blocked.expansions, 0)
        XCTAssertTrue(blocked.decisions.values.allSatisfy { $0.route == .unreachable })
        XCTAssertThrowsError(try tick(3, refusing: true))
        let reopened = try tick(3)
        XCTAssertEqual(reopened.decisions[0]?.route, path)
        XCTAssertEqual(reopened.decisions[0]?.attention?.observedAt, 1)
        XCTAssertEqual(reopened.decisions[63]?.route, .deferred)
    }

    func testRefusedApplicationKeepsMemoryFrontiersAndTurnForExactRetry() throws {
        enum Refusal: Error { case capacity }
        var actors = try group(3)
        var batch = NPCDecisionBatch()
        _ = try run(&batch, &actors, 1, expansions: 2)
        var control = batch
        var expected = actors
        let before = actors.mapValues { $0.knowledge(in: 1) }
        var attempts = [NPCDecisionBatch.Report]()
        XCTAssertThrowsError(try run(&batch, &actors, 2, invalid: 2, applying: { attempts.append($0) }))
        XCTAssertTrue(attempts.isEmpty)
        XCTAssertThrowsError(try run(&batch, &actors, 2, expansions: 3, applying: {
            attempts.append($0)
            throw Refusal.capacity
        })) { XCTAssertTrue($0 is Refusal) }
        XCTAssertEqual(actors.mapValues { $0.knowledge(in: 1) }, before)
        let accepted = try run(&batch, &actors, 2, expansions: 3, applying: { attempts.append($0) })
        XCTAssertEqual(attempts, [accepted, accepted])
        XCTAssertEqual(accepted, try run(&control, &expected, 2, expansions: 3))
        XCTAssertThrowsError(try run(&batch, &actors, 2, applying: { attempts.append($0) }))
        XCTAssertEqual(attempts.count, 2)
        for tick: UInt64 in 3...9 {
            XCTAssertEqual(try run(&batch, &actors, tick), try run(&control, &expected, tick))
        }
    }

    func testSaturationRotatesAndPreservesEveryFrontier() throws {
        var actors = try group(64)
        var batch = NPCDecisionBatch()
        let path: NPCDecision.Route = .path([[0, 0], [1, 0], [2, 0], [3, 0]])
        for tick: UInt64 in 1...192 {
            let report = try run(&batch, &actors, tick)
            XCTAssertEqual(report.searches, 1)
            XCTAssertEqual(report.expansions, 1)
            XCTAssertEqual(report.decisions.count, 64)
            for (id, decision) in report.decisions {
                XCTAssertEqual(decision.route, tick > 128 + id ? path : .deferred)
                XCTAssertEqual(decision.attention?.observedAt, tick)
            }
        }
        let cached = try run(&batch, &actors, 193)
        XCTAssertEqual(cached.searches, 0)
        XCTAssertEqual(cached.expansions, 0)
    }

    func testAtomicRejectionRestoresActorMemoryFrontierAndCursor() throws {
        var actors = try group(3)
        var batch = NPCDecisionBatch()
        _ = try run(&batch, &actors, 1, expansions: 2)
        let before = actors.mapValues { $0.knowledge(in: 1) }
        XCTAssertThrowsError(try run(&batch, &actors, 2, searches: 3, expansions: 6, invalid: 0))
        XCTAssertEqual(actors.mapValues { $0.knowledge(in: 1) }, before)
        let retry = try run(&batch, &actors, 2, expansions: 2)
        XCTAssertEqual(retry.expansions, 2)
        XCTAssertEqual(retry.decisions[1]?.route, .deferred)
        actors.removeValue(forKey: 1)
        let afterRemoval = try run(&batch, &actors, 3, searches: 2, expansions: 4)
        XCTAssertEqual(afterRemoval.searches, 2)
        XCTAssertEqual(afterRemoval.expansions, 4)
        XCTAssertNil(afterRemoval.decisions[1])
        XCTAssertThrowsError(try run(&batch, &actors, 3))
    }

    func testZeroCostSearchConsumesSlotAndRevisionInvalidatesCachedPaths() throws {
        var actors = try group(3)
        var batch = NPCDecisionBatch()
        let first = try run(&batch, &actors, 1, expansions: 4, goal: { Int($0) })
        XCTAssertEqual(first.searches, 1)
        XCTAssertEqual(first.expansions, 0)
        XCTAssertEqual(first.decisions[1]?.route, .deferred)
        let next = try run(&batch, &actors, 2, searches: 2, expansions: 3, goal: { Int($0) })
        XCTAssertEqual(next.expansions, 3)
        XCTAssertEqual(next.searches, 2)
        XCTAssertEqual(next.decisions[2]?.route, .path([[0, 0], [1, 0], [2, 0]]))
        let paused = try run(&batch, &actors, 3, expansions: 0, revision: 2, goal: { Int($0) })
        XCTAssertTrue(paused.decisions.values.allSatisfy { $0.route == .deferred })
        XCTAssertEqual(paused.searches, 0)
    }

    func testLimitsRejectBeforeSensingAndAllowSameTickRetry() throws {
        var batch = NPCDecisionBatch()
        var sparse = Actors(minimumCapacity: 4096)
        sparse[0] = try group(1)[0]
        XCTAssertThrowsError(try run(&batch, &sparse, 1))
        XCTAssertNil(sparse[0]?.knowledge(in: 1))
        var actors = try group(65)
        XCTAssertThrowsError(try run(&batch, &actors, 1))
        actors.removeValue(forKey: 64)
        XCTAssertThrowsError(try run(&batch, &actors, 1, searches: 65))
        XCTAssertThrowsError(try run(&batch, &actors, 1, expansions: .max))
        let valid = try run(&batch, &actors, 1, searches: 64, expansions: 4096)
        XCTAssertEqual(valid.searches, 64)
        XCTAssertEqual(valid.expansions, 192)
        actors.removeAll()
        XCTAssertTrue(try run(&batch, &actors, 2).decisions.isEmpty)
    }
}
