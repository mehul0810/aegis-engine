import AegisAssets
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
            for id in Array(page.knowledge.keys) { try page.setKnowledge(nil, for: id) }
            try page.save(to: store)
            XCTAssertTrue(try XCTUnwrap(store.load()).starts(with: "AEGWLD02".utf8))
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
