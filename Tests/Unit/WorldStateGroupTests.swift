import AegisAssets
import AegisCore
import Foundation
import XCTest

final class WorldStateGroupTests: XCTestCase {
    private func withStore(_ run: (CheckpointStore, URL) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        try run(CheckpointStore(directory: dir), dir)
    }

    private func fixture() throws -> WorldStateGroup {
        var a = WorldStatePage(region: 1, tick: 5)
        var b = WorldStatePage(region: 2, tick: 5)
        try a.set(entity: 9, cell: 1, value: -42)
        try b.set(entity: 8, cell: 2, value: 0)
        let task = try a.beginActivity(for: 9, id: 1, goal: 2, target: 8)
        try a.finishActivity(task, relationship: -3)
        try a.beginActivity(for: 9, id: 2, goal: 1, target: 8)
        let memory = try XCTUnwrap(NPCDecision.Knowledge(space: 7, tick: 5, capacity: 1, memoryTicks: 12,
            observations: [.init(id: 8, cell: .zero, sense: .hearing, observedAt: 4, strength: 1)]))
        try a.setKnowledge(memory, for: 9)
        try a.enqueue(id: 1, tick: 9, entity: 9, value: 3)
        try a.enqueue(id: 2, tick: 8, entity: 9, value: 1)
        try a.enqueue(id: 3, tick: 8, entity: 9, value: 2)
        try b.enqueue(id: 4, tick: 8, entity: 8, value: 0)
        return try WorldStateGroup([b, a])
    }

    func testAtomicTransferRestartRollbackAndRetry() throws {
        try withStore { store, dir in
            let original = try fixture()
            try original.save(to: store, replacing: nil)
            var next = original
            let token = try XCTUnwrap(next.pages[1]?.actorStates[9]?.activity)
            XCTAssertEqual(try next.transfer(entity: 9, from: 1, to: 2, cell: 4, observationSpace: 7),
                           [2: 5, 3: 6, 1: 7])
            XCTAssertThrowsError(try next.save(to: store, replacing: original) { throw POSIXError(.ENOSPC) })
            XCTAssertEqual(try WorldStateGroup.load(from: store), original)
            try next.save(to: store, replacing: original)
            var restored = try XCTUnwrap(WorldStateGroup.load(from: store))
            XCTAssertEqual(restored, next)
            XCTAssertThrowsError(try original.save(to: store, replacing: original))
            XCTAssertThrowsError(try original.save(to: store, replacing: nil))
            let old = try XCTUnwrap(restored.pages[1])
            XCTAssertTrue(old.pending.isEmpty && old.knowledge.isEmpty && old.actorStates.isEmpty && old.deltas.isEmpty)
            XCTAssertEqual(old.lastIssuedID, 3)
            var current = try XCTUnwrap(restored.pages[2])
            XCTAssertEqual(current.deltas[9], .init(cell: 4, value: -42))
            XCTAssertEqual(current.knowledge[9], original.pages[1]?.knowledge[9])
            XCTAssertEqual(current.actorStates[9]?.relationships[8], -3)
            XCTAssertEqual(current.pending.map(\.value), [0, 1, 2, 3])
            XCTAssertThrowsError(try current.finishActivity(token))
            let resumed = try XCTUnwrap(current.actorStates[9]?.activity)
            XCTAssertEqual(resumed.region, 2)
            try current.finishActivity(resumed)
            restored = try WorldStateGroup([old, current])
            XCTAssertEqual(try restored.transfer(entity: 9, from: 2, to: 1, cell: 1, observationSpace: 7),
                           [5: 4, 6: 5, 7: 6])
            XCTAssertNil(restored.pages[1]?.actorStates[9]?.activity)
            XCTAssertEqual(restored.pages[1]?.actorStates[9]?.lastActivityID, 2)
            XCTAssertEqual(restored.pages[2]?.pending.map(\.id), [4])
            let latest = dir.appendingPathComponent("checkpoint-0")
            try Data([1]).write(to: latest)
            XCTAssertEqual(try WorldStateGroup.load(from: store), original)
            try next.save(to: store, replacing: original)
            XCTAssertEqual(try WorldStateGroup.load(from: store), next)
        }
    }

    func testRejectsConflictsAndPartialTicksWithoutMoving() throws {
        let original = try fixture()
        var next = original
        XCTAssertThrowsError(try next.transfer(entity: 9, from: 1, to: 1, cell: 1, observationSpace: 7))
        XCTAssertThrowsError(try next.transfer(entity: 9, from: 1, to: 2, cell: 1, observationSpace: 1))
        XCTAssertEqual(next, original)
        var a = try XCTUnwrap(original.pages[1])
        var b = try XCTUnwrap(original.pages[2])
        XCTAssertThrowsError(try WorldStateGroup([a, a]))
        XCTAssertThrowsError(try WorldStateGroup([a]))
        XCTAssertFalse(try a.advance(to: 8, maximumEvents: 1) { _, old in old })
        for _ in 0..<2 {
            next = try WorldStateGroup([a, b])
            let before = next
            XCTAssertThrowsError(try next.transfer(entity: 9, from: 1, to: 2, cell: 3, observationSpace: 7))
            XCTAssertEqual(next, before)
            try b.advance(to: 8, maximumEvents: 1) { _, old in old }
        }
        try a.advance(to: 8, maximumEvents: 1) { _, old in old }
        try b.enqueue(id: .max, tick: 12, entity: 8, value: 0)
        next = try WorldStateGroup([a, b])
        let before = next
        XCTAssertThrowsError(try next.transfer(entity: 9, from: 1, to: 2, cell: 3, observationSpace: 7))
        XCTAssertEqual(next, before)
        try b.set(entity: 9, cell: 2, value: 1)
        XCTAssertThrowsError(try WorldStateGroup([a, b]))
    }

    func testLegacyPagesMigrateOnlyOutsideGroup() throws {
        func words(_ values: UInt64...) -> Data {
            var data = Data()
            for value in values { withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) } }
            return data
        }
        let legacy = Data("AEGWLD01".utf8) + words(1, 0, 0)
        let second = Data("AEGWLD02".utf8) + words(2, 0, 0, 0, 0)
        var bytes = Data("AEGGRP01".utf8) + words(2, 1, UInt64(legacy.count))
        bytes.append(legacy)
        bytes.append(words(2, UInt64(second.count)))
        bytes.append(second)
        try withStore { store, _ in
            try store.save(bytes, validate: { _ in })
            XCTAssertThrowsError(try WorldStateGroup.load(from: store))
            XCTAssertEqual(try store.load(), bytes)
        }
        try withStore { store, _ in
            try store.save(legacy, validate: { _ in })
            XCTAssertEqual(try WorldStatePage.load(from: store, region: 1), WorldStatePage(region: 1, tick: 0))
        }
    }

    func testEnvelopeBoundsAndMalformedChecksummedPayloads() throws {
        try withStore { store, _ in
            let initial = try fixture()
            try initial.save(to: store, replacing: nil)
            let bytes = try XCTUnwrap(store.load())
            var huge = [WorldStatePage]()
            for region in 1...3 {
                var page = WorldStatePage(region: UInt64(region), tick: 1)
                for id in 0..<1024 { try page.set(entity: UInt64(region * 1024 + id), cell: 1, value: 0) }
                huge.append(page)
            }
            XCTAssertThrowsError(try WorldStateGroup(huge).save(to: store, replacing: nil)) {
                XCTAssertEqual($0 as? WorldStateGroup.Failure, .capacity)
            }
            XCTAssertEqual(try store.load(), bytes)
            var cases = [Data(bytes.dropLast()), bytes + Data([0]), Data(bytes.prefix(12))]
            for index in [0, 8, 16, 24, 32] {
                var bad = bytes
                bad[index] = 255
                cases.append(bad)
            }
            for bad in cases {
                try store.save(bad, validate: { _ in })
                XCTAssertThrowsError(try WorldStateGroup.load(from: store))
                XCTAssertThrowsError(try initial.save(to: store, replacing: initial))
                XCTAssertEqual(try store.load(), bad)
            }
        }
    }
}
