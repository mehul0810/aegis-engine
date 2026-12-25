@testable import AegisAssets
import AegisCore
import Foundation
import XCTest

final class DormantActivityLifecycleTests: XCTestCase {
    private func observer(target: UInt64, memoryTicks: UInt64 = 4) throws -> NPCDecision {
        var mind = try XCTUnwrap(NPCDecision(memoryCapacity: 2, memoryTicks: memoryTicks,
                                            sightRadius: 4, cosHalfFOV: 0))
        _ = try mind.advance(tick: 1, observer: .zero, facing: [1, 0],
            stimuli: [.init(id: target, cell: [1, 0], visible: true, hearingRadius: 0, strength: 1)],
            grid: nil, routeExpansionBudget: 0, hasLineOfSight: { _, _ in true }, utility: { _, _ in 1 })
        return mind
    }

    func testProtectedCallbacksExpireOnSuspensionAndResumeWithoutResettingProgress() throws {
        var page = WorldStatePage(region: 3, tick: 1)
        try page.set(entity: 1, cell: 2, value: 0)
        try page.set(entity: 9, cell: 3, value: 0)
        let prior = try page.beginActivity(for: 1, id: 1, goal: 4, target: 9)
        try page.finishActivity(prior, relationship: 2)
        _ = try page.beginTransferProtectedActivity(for: 1, id: 2, goal: 4, target: 9)
        var minds: [UInt64: NPCDecision] = [1: try observer(target: 9)]
        let timeline = WorldStatePage.ActivityTimeline()
        let staleMinds = minds
        let old = try timeline.advance(timeline.captureActive(for: 1, in: page, observationSpace: 7, decisions: minds), in: &page)
        try page.exchangeDecisions(at: 1, in: 7, actors: &minds, suspending: [1], resuming: [])
        XCTAssertTrue(minds.isEmpty)
        XCTAssertEqual(page.actorStates[1]?.activity?.step, 1)
        XCTAssertEqual(page.actorStates[1]?.activity?.transferGeneration, 1)
        let suspended = page
        XCTAssertThrowsError(try timeline.advance(old, in: &page))
        XCTAssertThrowsError(try timeline.finish(old, in: &page, relationship: 99))
        XCTAssertThrowsError(try timeline.captureActive(for: 1, in: page, observationSpace: 7, decisions: minds))
        XCTAssertEqual(page, suspended)
        // Even a low-level callback captured during dormancy must not affect the resumed activity.
        let dormant = try timeline.capture(for: 1, in: page)

        // Change a world entity while no actor is observing. Only the page changes.
        try page.enqueue(id: 1, tick: 3, entity: 9, value: 7)
        XCTAssertTrue(try page.advance(to: 6, maximumEvents: 2) { _, _ in 7 })
        var restored = try WorldStatePage.decode(page.encoded(), region: 3)
        try restored.exchangeDecisions(at: 6, in: 7, actors: &minds, suspending: [],
            resuming: [.init(id: 1, sightRadius: 4, cosHalfFOV: 0)])
        XCTAssertEqual(restored.actorStates[1]?.activity?.step, 1)
        XCTAssertEqual(restored.actorStates[1]?.activity?.transferGeneration, 2)
        XCTAssertEqual(restored.actorStates[1]?.relationships[9], 2)
        XCTAssertEqual(restored.knowledge[1]?.tick, 6)
        XCTAssertEqual(restored.knowledge[1]?.observations, [])
        XCTAssertEqual(minds[1]?.knowledge(in: 7), restored.knowledge[1])
        let fresh = WorldStatePage.ActivityTimeline()
        XCTAssertThrowsError(try fresh.captureActive(for: 1, in: restored, observationSpace: 7,
                                                      decisions: staleMinds))
        XCTAssertThrowsError(try fresh.captureActive(for: 1, in: restored, observationSpace: 8,
                                                      decisions: minds))
        let current = try fresh.captureActive(for: 1, in: restored, observationSpace: 7, decisions: minds)
        XCTAssertThrowsError(try timeline.advance(old, in: &restored))
        XCTAssertThrowsError(try timeline.finish(dormant, in: &restored, relationship: 99))
        XCTAssertThrowsError(try fresh.advance(old, in: &restored))

        // The expired observation is not proof that the earlier contact is present.
        // Use only actual observed facts in the game-owned planner.
        let planner = try XCTUnwrap(NPCActionPlanner(actions: [
            .init(id: 1, requires: 1, adds: 4),
            .init(id: 2, requires: 2, adds: 4)
        ], maximumStates: 4))
        XCTAssertEqual(planner.plan(known: 0, goal: 4), .unreachable)
        let rechecked = try fresh.replan(current, in: &restored, id: 3, goal: 4, target: 9)
        XCTAssertEqual(restored.actorStates[1]?.activity?.step, 0)
        XCTAssertThrowsError(try fresh.finish(current, in: &restored, relationship: 99))
        // This explicit, new game-confirmed result can complete once.
        XCTAssertEqual(planner.plan(known: 2, goal: 4), .plan([2]))
        try fresh.finish(rechecked, in: &restored, relationship: 3, consequences: [
            .init(id: 2, tick: 7, entity: 9, value: 1)
        ])
        XCTAssertThrowsError(try fresh.finish(rechecked, in: &restored, relationship: 99,
                                               consequences: [.init(id: 3, tick: 8, entity: 9, value: 1)]))
        let reopened = try WorldStatePage.decode(restored.encoded(), region: 3)
        XCTAssertNil(reopened.actorStates[1]?.activity)
        XCTAssertEqual(reopened.actorStates[1]?.relationships[9], 3)
        XCTAssertEqual(reopened.pending.map(\.id), [2])
        restored = reopened
        XCTAssertTrue(try restored.advance(to: 8, maximumEvents: 1) { $1 + $0.value })
        XCTAssertEqual(restored.deltas[9]?.value, 8)
        XCTAssertTrue(try restored.advance(to: 9, maximumEvents: 1) { _, value in
            XCTFail("Duplicate consequence")
            return value
        })
    }

    func testInvalidConsequenceAndGenerationOverflowRollBackWholeBatch() throws {
        var page = WorldStatePage(region: 3, tick: 1)
        for id in 1...2 {
            try page.set(entity: UInt64(id), cell: 2, value: 0)
            _ = try page.beginTransferProtectedActivity(for: UInt64(id), id: 1, goal: 4, target: 9)
        }
        let timeline = WorldStatePage.ActivityTimeline()
        var minds: [UInt64: NPCDecision] = [1: try observer(target: 9), 2: try observer(target: 9)]
        let callback = try timeline.captureActive(for: 1, in: page, observationSpace: 7, decisions: minds)
        let before = page
        XCTAssertThrowsError(try timeline.finish(callback, in: &page, relationship: 1, consequences: [
            .init(id: 1, tick: 2, entity: 1, value: 1),
            .init(id: 2, tick: 2, entity: 9, value: 1) // invalid late effect
        ]))
        XCTAssertEqual(page, before)
        let full = Array(repeating: WorldStatePage.ActivityConsequence(id: 1, tick: 2, entity: 1, value: 1),
                         count: WorldStatePage.maximumBatch + 1)
        XCTAssertThrowsError(try timeline.finish(callback, in: &page, consequences: full))
        XCTAssertEqual(page, before)

        // V5 with two actors, no relationships: the last row's generation
        // is the eight bytes immediately before its flags byte.
        var bytes = page.encoded()
        bytes.replaceSubrange((bytes.count - 9)..<(bytes.count - 1), with: Data(repeating: 255, count: 8))
        var exhausted = try WorldStatePage.decode(bytes, region: 3)
        let original = exhausted
        let known = minds.mapValues { $0.knowledge(in: 7) }
        XCTAssertThrowsError(try exhausted.exchangeDecisions(at: 1, in: 7, actors: &minds,
                                                               suspending: [1, 2], resuming: []))
        XCTAssertEqual(exhausted, original)
        XCTAssertEqual(minds.mapValues { $0.knowledge(in: 7) }, known)
        // Successful retry on a valid page revokes the prior callback.
        try page.exchangeDecisions(at: 1, in: 7, actors: &minds, suspending: [1, 2], resuming: [])
        XCTAssertThrowsError(try timeline.finish(callback, in: &page, relationship: 99))
        XCTAssertTrue(minds.isEmpty)
    }
}
