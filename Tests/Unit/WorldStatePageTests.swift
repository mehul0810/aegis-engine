@testable import AegisAssets
import AegisCore
import Foundation
import XCTest

final class WorldStatePageTests: XCTestCase {
    private func withStore(_ body: (CheckpointStore, URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try body(CheckpointStore(directory: root), root)
    }

    private func observing(_ target: UInt64) throws -> NPCDecision {
        var actor = try XCTUnwrap(NPCDecision(memoryCapacity: 1, memoryTicks: 4,
                                              sightRadius: 3, cosHalfFOV: 0))
        _ = try actor.advance(tick: 1, observer: .zero, facing: [1, 0],
            stimuli: [.init(id: target, cell: [1, 0], visible: true, hearingRadius: 0, strength: 1)],
            grid: nil, routeExpansionBudget: 0, hasLineOfSight: { _, _ in true }, utility: { _, _ in 1 })
        return actor
    }

    func testDecisionExchangeSurvivesSaveAndWaitsForCompletedEventTick() throws {
        try withStore { store, _ in
            var page = WorldStatePage(region: 3, tick: 1)
            try page.set(entity: 1, cell: 2, value: 0)
            try page.set(entity: 2, cell: 3, value: 0)
            let task = try page.beginActivity(for: 1, id: 1, goal: 2, target: 10)
            try page.enqueue(id: 1, tick: 5, entity: 1, value: 2)
            try page.enqueue(id: 2, tick: 5, entity: 1, value: 3)
            var actors: [UInt64: NPCDecision] = [1: try observing(10), 2: try observing(11)]
            try page.exchangeDecisions(at: 1, in: 9, actors: &actors, suspending: [2, 1], resuming: [])
            XCTAssertTrue(actors.isEmpty)
            try page.save(to: store)
            var restored = try XCTUnwrap(WorldStatePage.load(from: store, region: 3))
            let first = WorldStatePage.DecisionResume(id: 1, sightRadius: 3, cosHalfFOV: 0)
            XCTAssertFalse(try restored.advance(to: 5, maximumEvents: 1) { $1 + $0.value })
            XCTAssertThrowsError(try restored.exchangeDecisions(at: 5, in: 9, actors: &actors,
                suspending: [], resuming: [first]))
            XCTAssertTrue(actors.isEmpty)
            XCTAssertTrue(try restored.advance(to: 5, maximumEvents: 1) { $1 + $0.value })
            try restored.exchangeDecisions(at: 5, in: 9, actors: &actors, suspending: [], resuming: [first])
            XCTAssertEqual(actors[1]?.knowledge(in: 9)?.observations.first?.observedAt, 1)
            XCTAssertEqual(restored.deltas[1]?.value, 5)
            XCTAssertEqual(restored.actorStates[1]?.activity, task)
            try restored.finishActivity(task, relationship: 7)
            XCTAssertThrowsError(try restored.finishActivity(task, relationship: 8))
            XCTAssertTrue(try restored.advance(to: 6, maximumEvents: 1) { _, _ in XCTFail(); return 0 })
            try restored.exchangeDecisions(at: 6, in: 9, actors: &actors, suspending: [],
                resuming: [.init(id: 2, sightRadius: 3, cosHalfFOV: 0)])
            XCTAssertEqual(actors[2]?.knowledge(in: 9)?.observations, [])
            XCTAssertEqual(restored.actorStates[1]?.relationships[10], 7)
        }
    }

    func testDecisionExchangeRollsBackLateFailureAndRetriesAtCapacity() throws {
        var page = WorldStatePage(region: 3, tick: 1)
        try page.set(entity: 0, cell: 2, value: 0)
        try page.set(entity: 64, cell: 3, value: 0)
        try page.setKnowledge(observing(99).knowledge(in: 8), for: 64)
        let mind = try observing(77)
        var actors = Dictionary(uniqueKeysWithValues: (0..<64).map { (UInt64($0), mind) })
        let resume = WorldStatePage.DecisionResume(id: 64, sightRadius: 3, cosHalfFOV: 0)
        let before = page
        let initial = actors.mapValues { $0.knowledge(in: 8) }
        XCTAssertThrowsError(try page.exchangeDecisions(at: 1, in: 8, actors: &actors,
            suspending: [], resuming: [resume]))
        XCTAssertThrowsError(try page.exchangeDecisions(at: 1, in: 7, actors: &actors,
            suspending: [0], resuming: [resume]))
        XCTAssertThrowsError(try page.exchangeDecisions(at: 1, in: 8, actors: &actors,
            suspending: [0, 0], resuming: [resume]))
        XCTAssertThrowsError(try page.exchangeDecisions(at: 2, in: 8, actors: &actors,
            suspending: [0], resuming: [resume]))
        XCTAssertEqual(page, before)
        XCTAssertEqual(actors.mapValues { $0.knowledge(in: 8) }, initial)
        try page.exchangeDecisions(at: 1, in: 8, actors: &actors, suspending: [0], resuming: [resume])
        XCTAssertEqual(actors.count, 64)
        XCTAssertNil(actors[0])
        XCTAssertEqual(actors[64]?.knowledge(in: 8)?.observations.first?.id, 99)
        XCTAssertEqual(page.knowledge[0]?.observations.first?.id, 77)
    }

    private func fixture() throws -> WorldStatePage {
        var page = WorldStatePage(region: 9, tick: 0)
        try page.set(entity: 1, cell: 2, value: 1)
        try page.set(entity: 2, cell: 2, value: -1)
        try page.set(entity: 2, cell: 3, value: 4)
        try page.enqueue(id: 1, tick: 9, entity: 1, value: 0)
        try page.enqueue(id: 2, tick: 5, entity: 2, value: 7)
        try page.enqueue(id: 3, tick: 5, entity: 2, value: 8)
        return page
    }

    func testDormantCatchUpAcrossRestartMatchesContinuousState() throws {
        try withStore { store, root in
            func reduce(_ event: WorldStatePage.Event, _ value: Int64) -> Int64 {
                event.entity == 1 ? event.value : value * 10 + event.value
            }
            var reference = try fixture()
            var page = reference
            for tick in 1...10 {
                XCTAssertTrue(try reference.advance(to: UInt64(tick), maximumEvents: 4, apply: reduce))
            }
            XCTAssertNil(try WorldStatePage.load(from: store, region: 9))
            XCTAssertFalse(try page.advance(to: 10, maximumEvents: 1, apply: reduce))
            XCTAssertEqual(page.tick, 5)
            XCTAssertEqual(page.pending.map(\.id), [3, 1])
            try page.save(to: store)
            let reopened = try CheckpointStore(directory: root)
            var restored = try XCTUnwrap(WorldStatePage.load(from: reopened, region: 9))
            XCTAssertThrowsError(try restored.advance(to: 4, maximumEvents: 1, apply: reduce))
            XCTAssertTrue(try restored.advance(to: 10, maximumEvents: 2, apply: reduce))
            XCTAssertEqual(restored, reference)
            XCTAssertEqual(restored.deltas[1]?.value, 0)
            XCTAssertEqual(restored.deltas[2]?.cell, 3)
            XCTAssertEqual(restored.deltas[2]?.value, 478)
            XCTAssertThrowsError(try restored.enqueue(id: 3, tick: 11, entity: 1, value: 2))
            XCTAssertTrue(try restored.advance(to: .max, maximumEvents: 1) { _, old in
                XCTFail("Consumed event delivered twice")
                return old
            })
        }
    }

    func testDormantMovesSurviveSplitBatchAndRollback() throws {
        try withStore { store, _ in
            func move(_ event: WorldStatePage.Event, _ old: WorldStatePage.Delta) -> WorldStatePage.Delta {
                .init(cell: old.cell + 1, value: old.value * 10 + event.value)
            }
            let original = try fixture()
            var reference = original
            XCTAssertThrowsError(try reference.advanceEntities(to: 5, maximumEvents: 2) { event, old in
                if event.id == 3 { throw WorldStatePage.Failure.invalid }
                return move(event, old)
            })
            XCTAssertEqual(reference, original)
            XCTAssertTrue(try reference.advanceEntities(to: 5, maximumEvents: 2, apply: move))
            XCTAssertEqual(reference.deltas[2], .init(cell: 5, value: 478))
            var split = original
            XCTAssertFalse(try split.advanceEntities(to: 5, maximumEvents: 1, apply: move))
            try split.save(to: store)
            var restored = try XCTUnwrap(WorldStatePage.load(from: store, region: 9))
            XCTAssertTrue(try restored.advanceEntities(to: 5, maximumEvents: 1, apply: move))
            XCTAssertEqual(restored, reference)
        }
    }

    func testReducerAndPublicationFailureLeaveLastGoodState() throws {
        try withStore { store, root in
            let original = try fixture()
            try original.save(to: store)
            var page = original
            XCTAssertThrowsError(try page.advance(to: 10, maximumEvents: 3) { event, _ in
                if event.id == 3 { throw WorldStatePage.Failure.invalid }
                return event.value
            })
            XCTAssertEqual(page, original)
            XCTAssertTrue(try page.advance(to: 10, maximumEvents: 3) { event, _ in event.value })
            XCTAssertThrowsError(try page.save(to: store) { throw CocoaError(.fileWriteOutOfSpace) })
            XCTAssertEqual(try WorldStatePage.load(from: store, region: 9), original)
            XCTAssertThrowsError(try WorldStatePage(region: 10, tick: 0).save(to: store))
            try page.save(to: store)
            XCTAssertEqual(try WorldStatePage.load(from: store, region: 9), page)
            try Data([0]).write(to: root.appendingPathComponent("checkpoint-0"))
            XCTAssertEqual(try WorldStatePage.load(from: store, region: 9), original)
            try page.save(to: store)
            XCTAssertEqual(try WorldStatePage.load(from: store, region: 9), page)
        }
    }

    private func payload(_ magic: String, _ words: [UInt64]) -> Data {
        var bytes = Data(magic.utf8)
        for word in words { withUnsafeBytes(of: word.bigEndian) { bytes.append(contentsOf: $0) } }
        return bytes
    }

    func testMigrationAndSchemaRejection() throws {
        try withStore { store, _ in
            try store.save(payload("AEGWLD01", [9, 2, 1, 3, 4, .max]), validate: { _ in })
            var page = try XCTUnwrap(WorldStatePage.load(from: store, region: 9))
            XCTAssertEqual(page.deltas[3]?.value, -1)
            try page.enqueue(id: 1, tick: 3, entity: 3, value: 6)
            try page.save(to: store)
            XCTAssertTrue(try XCTUnwrap(store.load()).starts(with: "AEGWLD02".utf8))
            XCTAssertEqual(try WorldStatePage.load(from: store, region: 9), page)
        }
        for words: [UInt64] in [[9, 0, .max, 1, 0], [9, 0, 1, 1, 0], [9, 0, 0, 1, 1, 1, 2, 3, 4],
                                [9, 0, 2, 0, 0, 1, 2, 3, 1, 4, 5],
                                [9, 0, 1, 2, 2, 1, 2, 3, 2, 5, 1, 1, 1, 5, 1, 2]] {
            try withStore { store, _ in
                try store.save(payload("AEGWLD02", words), validate: { _ in })
                XCTAssertThrowsError(try WorldStatePage.load(from: store, region: 9))
            }
        }
    }

    func testFullKnowledgePageUsesOneGenerationAndSurvivesPublicationFailure() throws {
        try withStore { store, _ in
            let observations: [NPCDecision.Memory] = (0..<32).map {
                .init(id: UInt64($0), cell: [-1, $0], sense: $0 == 0 ? .sight : .hearing,
                      observedAt: 4, strength: 0.75)
            }
            let known = try XCTUnwrap(NPCDecision.Knowledge(space: .max, tick: 6, capacity: 32,
                                                           memoryTicks: 10, observations: observations))
            var page = WorldStatePage(region: 9, tick: 6)
            XCTAssertThrowsError(try page.setKnowledge(known, for: 1))
            for id in 1...WorldStatePage.maximumDeltas {
                try page.set(entity: UInt64(id), cell: 2, value: 1)
            }
            for id in 1...WorldStatePage.maximumPending {
                try page.enqueue(id: UInt64(id), tick: 10, entity: 1, value: 1)
            }
            try page.save(to: store)
            let original = page
            for id in (1...WorldStatePage.maximumObservers).reversed() {
                try page.setKnowledge(known, for: UInt64(id))
            }
            XCTAssertThrowsError(try page.setKnowledge(known, for: 15))
            try page.setKnowledge(known, for: 1)
            XCTAssertThrowsError(try page.save(to: store) { throw WorldStatePage.Failure.invalid })
            XCTAssertEqual(try WorldStatePage.load(from: store, region: 9), original)
            XCTAssertTrue(try page.advance(to: 9, maximumEvents: 1) { _, old in old })
            XCTAssertThrowsError(try page.setKnowledge(known, for: 1))
            try page.save(to: store)
            XCTAssertEqual(try store.load()?.count, 63_192)
            XCTAssertEqual(try WorldStatePage.load(from: store, region: 9), page)
            var full = page
            for actor: UInt64 in (1...14).reversed() {
                for id: UInt64 in 1...7 {
                    let task = try full.beginActivity(for: actor, id: id, goal: 1, target: 8 - id)
                    try full.finishActivity(task, relationship: Int64(id))
                }
            }
            XCTAssertThrowsError(try full.beginActivity(for: 15, id: 1, goal: 1, target: 1))
            let extra = try full.beginActivity(for: 1, id: 8, goal: 1, target: 8)
            let before = full
            XCTAssertThrowsError(try full.finishActivity(extra, relationship: 8))
            XCTAssertEqual(full, before)
            try full.forgetRelationship(for: 1, target: 7)
            try full.finishActivity(extra, relationship: 8)
            try full.save(to: store)
            XCTAssertEqual(try store.load()?.count, 65_440)
            XCTAssertEqual(try WorldStatePage.load(from: store, region: 9), full)
            var protectedFull = full
            try protectedFull.beginTransferProtectedActivity(for: 1, id: 9, goal: 1, target: 8)
            try protectedFull.save(to: store)
            XCTAssertEqual(try store.load()?.count, 65_430)
            XCTAssertEqual(try WorldStatePage.load(from: store, region: 9), protectedFull)
            for id in Array(page.knowledge.keys) { try page.setKnowledge(nil, for: id) }
            try page.save(to: store)
            XCTAssertTrue(try XCTUnwrap(store.load()).starts(with: "AEGWLD02".utf8))
        }
    }

    func testProtectedActivityFormatBoundsAndLegacyCompatibility() throws {
        var page = WorldStatePage(region: 1, tick: 0)
        try page.set(entity: 1, cell: 1, value: 0)
        try page.set(entity: 2, cell: 2, value: 0)
        let legacy = try page.beginActivity(for: 2, id: 1, goal: 1, target: 1)
        let v4 = page.encoded()
        XCTAssertTrue(v4.starts(with: Data("AEGWLD04".utf8)))
        XCTAssertEqual(try WorldStatePage.decode(v4, region: 1), page)
        let protected = try page.beginTransferProtectedActivity(for: 1, id: 1, goal: 1, target: 2)
        let v5 = page.encoded()
        XCTAssertTrue(v5.starts(with: Data("AEGWLD05".utf8)))
        XCTAssertEqual(v5.count, 186)
        XCTAssertEqual(try WorldStatePage.decode(v5, region: 1), page)
        XCTAssertNil(legacy.transferGeneration)
        XCTAssertEqual(protected.transferGeneration, 0)
        let advanced = try page.advanceActivity(protected)
        XCTAssertEqual(advanced.transferGeneration, 0)
        for size in 0..<v5.count {
            XCTAssertThrowsError(try WorldStatePage.decode(Data(v5.prefix(size)), region: 1), "truncated \(size)")
        }
        // Header is 40 bytes, then two 24-byte deltas and two 49-byte actor rows.
        for (offset, value): (Int, UInt8) in [(136, 0x88), (177, 1), (185, 0x08)] {
            var invalid = v5
            invalid[offset] = value
            XCTAssertThrowsError(try WorldStatePage.decode(invalid, region: 1), "byte \(offset)")
        }
        var inactive = v5
        inactive.replaceSubrange(104..<128, with: Data(repeating: 0, count: 24)) // goal, target, step
        XCTAssertThrowsError(try WorldStatePage.decode(inactive, region: 1))
        var exhausted = v5
        exhausted.replaceSubrange(128..<136, with: Data(repeating: 0xff, count: 8))
        let exhaustedPage = try WorldStatePage.decode(exhausted, region: 1)
        var group = try WorldStateGroup([exhaustedPage, WorldStatePage(region: 2, tick: 0)])
        let before = group
        XCTAssertThrowsError(try group.transfer(entity: 1, from: 1, to: 2, cell: 3, observationSpace: 1))
        XCTAssertEqual(group, before)
        try page.finishActivity(advanced)
        XCTAssertTrue(page.encoded().starts(with: Data("AEGWLD05".utf8)))
        XCTAssertEqual(try WorldStatePage.decode(page.encoded(), region: 1), page)
    }

    func testProtectedCompletionRemainsPublishableAtGroupCapacity() throws {
        try withStore { store, _ in
            var page = WorldStatePage(region: 1, tick: 0)
            try page.set(entity: 1, cell: 1, value: 0)
            let prior = try page.beginTransferProtectedActivity(for: 1, id: 1, goal: 1, target: 2)
            try page.finishActivity(prior, relationship: 1)
            let active = try page.beginTransferProtectedActivity(for: 1, id: 2, goal: 1, target: 2)
            let other = WorldStatePage(region: 2, tick: 0)
            let length = 16 + 16 + page.encoded().count + 16 + other.encoded().count
            let data = Data(repeating: 7, count: CheckpointStore.maximumPayload - length)
            let before = try WorldStateGroup([page, other], simulation: data)
            func validate(_ bytes: Data, _ group: WorldStateGroup) throws {
                guard bytes == data, group.pages.count == 2 else { throw WorldStateGroup.Failure.invalid }
            }
            try before.save(to: store, replacing: nil, validatingSimulation: validate)
            XCTAssertEqual(try store.load()?.count, CheckpointStore.maximumPayload)
            try page.finishActivity(active, relationship: 2)
            let after = try WorldStateGroup([page, other], simulation: data)
            try after.save(to: store, replacing: before, validatingSimulation: validate)
            XCTAssertEqual(try WorldStateGroup.loadSimulation(from: store, validatingSimulation: validate), after)
            XCTAssertEqual(after.pages[1]?.actorStates[1]?.relationships[2], 2)
        }
    }

    func testChecksummedMalformedKnowledgeRejectsBeforePublication() throws {
        let valid: [UInt64] = [9, 5, 1, 0, 0, 1, 1, 2, 3,
                               1, 9, 5, 2, 4, 1, 4, 0, 0, 1, 5, Double(1).bitPattern]
        for (index, value): (Int, UInt64) in [(5, 0), (5, .max), (9, 2), (11, 6), (12, .max),
                                             (14, .max), (14, 2), (16, 1_000_001), (18, 2), (19, 6),
                                             (20, Double.nan.bitPattern)] {
            try withStore { store, _ in
                var bad = valid
                bad[index] = value
                let bytes = payload("AEGWLD03", bad)
                try store.save(bytes, validate: { _ in })
                XCTAssertThrowsError(try WorldStatePage.load(from: store, region: 9))
                XCTAssertThrowsError(try fixture().save(to: store))
                XCTAssertEqual(try store.load(), bytes)
            }
        }
    }

    func testDormantReplanIsAtomicAndOnlyReplacementCanFinish() throws {
        try withStore { store, _ in
            var page = WorldStatePage(region: 9, tick: 1)
            try page.set(entity: 1, cell: 2, value: 0)
            let prior = try page.beginActivity(for: 1, id: 1, goal: 2, target: 8)
            try page.finishActivity(prior, relationship: -3)
            try page.beginTransferProtectedActivity(for: 1, id: 2, goal: 2, target: 8)
            let owner = WorldStatePage.ActivityTimeline()
            let old = try owner.advance(owner.capture(for: 1, in: page), in: &page)
            try page.save(to: store)
            var restored = try XCTUnwrap(WorldStatePage.load(from: store, region: 9))
            let active = WorldStatePage.ActivityTimeline()
            let current = try active.capture(for: 1, in: restored)
            for (callback, id, goal) in [(old, UInt64(3), UInt64(1)), (current, 2, 1), (current, 3, 0)] {
                XCTAssertThrowsError(try active.replan(callback, in: &restored, id: id, goal: goal, target: 10))
                XCTAssertEqual(restored.encoded(), page.encoded())
            }
            let replacement = try active.replan(current, in: &restored, id: 3, goal: 1, target: 10)
            XCTAssertEqual(restored.actorStates[1]?.activity?.step, 0)
            XCTAssertEqual(restored.actorStates[1]?.activity?.transferGeneration, 0)
            XCTAssertThrowsError(try active.finish(current, in: &restored, relationship: 99))
            XCTAssertEqual(restored.actorStates[1]?.relationships, [8: -3])
            try active.finish(replacement, in: &restored, relationship: 7)
            XCTAssertThrowsError(try active.finish(replacement, in: &restored, relationship: 99))
            try restored.save(to: store)
            let reopened = try XCTUnwrap(WorldStatePage.load(from: store, region: 9))
            XCTAssertEqual(reopened.actorStates[1]?.relationships, [8: -3, 10: 7])
            XCTAssertNil(reopened.actorStates[1]?.activity)
        }
    }

    func testActivityProgressAndRelationshipCommitOnceAcrossRestart() throws {
        try withStore { store, _ in
            var page = try fixture()
            XCTAssertThrowsError(try page.beginActivity(for: 3, id: 1, goal: 1, target: 8))
            XCTAssertThrowsError(try page.beginActivity(for: 1, id: 1, goal: 0, target: 8))
            let first = try page.beginActivity(for: 1, id: 1, goal: 9, target: .max)
            XCTAssertThrowsError(try page.beginActivity(for: 1, id: 2, goal: 9, target: 8))
            let second = try page.advanceActivity(first)
            try page.save(to: store)
            var loaded = try XCTUnwrap(WorldStatePage.load(from: store, region: 9))
            XCTAssertEqual(loaded.actorStates[1]?.activity, second)
            XCTAssertThrowsError(try loaded.finishActivity(first, relationship: 7))
            XCTAssertThrowsError(try loaded.advanceActivity(first))
            var other = WorldStatePage(region: 8, tick: 0)
            try other.set(entity: 1, cell: 2, value: 1)
            let different = try other.beginActivity(for: 1, id: 1, goal: 9, target: .max)
            XCTAssertThrowsError(try loaded.finishActivity(other.advanceActivity(different)))
            XCTAssertEqual(loaded, page)
            try loaded.finishActivity(second, relationship: .min)
            XCTAssertThrowsError(try loaded.save(to: store) { throw WorldStatePage.Failure.invalid })
            XCTAssertEqual(try WorldStatePage.load(from: store, region: 9), page)
            try loaded.save(to: store)
            var restored = try XCTUnwrap(WorldStatePage.load(from: store, region: 9))
            XCTAssertEqual(restored.actorStates[1]?.relationships, [.max: .min])
            XCTAssertThrowsError(try restored.finishActivity(second, relationship: 0))
            XCTAssertThrowsError(try restored.beginActivity(for: 1, id: 1, goal: 9, target: .max))
            XCTAssertEqual(restored, loaded)
            let cancelled = try restored.beginActivity(for: 1, id: 2, goal: 9, target: .max)
            try restored.finishActivity(cancelled)
            XCTAssertEqual(restored.actorStates[1]?.relationships, [.max: .min])
        }
    }

    func testMalformedActivityPagesRejectWithoutReplacement() throws {
        // Header, one delta, one active actor and two directed relationships.
        let valid: [UInt64] = [9, 5, 1, 0, 0, 0, 1, 1, 2, 3, 1, 7, 1, 4, 2, 2, 4, 0, 6, 1]
        var cases = [Array(valid.dropLast()), Array(valid.prefix(12)), valid + [0]]
        for (index, value): (Int, UInt64) in [(6, 0), (6, .max), (10, 9), (11, 0),
            (12, 0), (15, .max), (18, 4), (18, 2)] {
            var bad = valid
            bad[index] = value
            cases.append(bad)
        }
        var duplicate = valid + Array(valid.dropFirst(10))
        duplicate[6] = 2
        cases.append(duplicate)
        for words in cases {
            try withStore { store, _ in
                let bytes = payload("AEGWLD04", words)
                try store.save(bytes, validate: { _ in })
                XCTAssertThrowsError(try WorldStatePage.load(from: store, region: 9))
                XCTAssertThrowsError(try fixture().save(to: store))
                XCTAssertEqual(try store.load(), bytes)
            }
        }
    }

    func testPageBoundsBeforeMutation() throws {
        var page = WorldStatePage(region: .max, tick: 1)
        XCTAssertThrowsError(try page.enqueue(id: 1, tick: 2, entity: 0, value: 0))
        for id in 0..<WorldStatePage.maximumDeltas {
            try page.set(entity: UInt64(id), cell: .max, value: .min)
        }
        for id in 1...WorldStatePage.maximumPending {
            try page.enqueue(id: UInt64(id), tick: 2, entity: 0, value: .max)
        }
        let full = page
        XCTAssertThrowsError(try page.set(entity: .max, cell: 0, value: 0))
        XCTAssertThrowsError(try page.enqueue(id: .max, tick: 2, entity: 0, value: 0))
        XCTAssertThrowsError(try page.advance(to: 2, maximumEvents: 65) { _, old in old })
        XCTAssertEqual(page, full)
        try withStore { store, _ in
            try page.save(to: store)
            XCTAssertEqual(try store.load()?.count, 41_008)
            XCTAssertEqual(try WorldStatePage.load(from: store, region: .max), full)
        }
    }
}
