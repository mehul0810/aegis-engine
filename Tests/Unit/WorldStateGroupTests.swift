@testable import AegisAssets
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

    func testActivityTokenCannotReviveAfterRoundTripAndRestart() throws {
        try withStore { store, dir in
            var a = WorldStatePage(region: 1, tick: 5)
            let b = WorldStatePage(region: 2, tick: 5)
            try a.set(entity: 9, cell: 1, value: -42)
            let stale = try a.beginTransferProtectedActivity(for: 9, id: 2, goal: 1, target: 8)
            let original = try WorldStateGroup([a, b])
            try original.save(to: store, replacing: nil)
            var moved = original
            try moved.transfer(entity: 9, from: 1, to: 2, cell: 4, observationSpace: 7)
            let emptyRetained = try XCTUnwrap(moved.pages[1])
            XCTAssertTrue(emptyRetained.actorStates.isEmpty)
            XCTAssertTrue(emptyRetained.encoded().starts(with: Data("AEGWLD05".utf8)))
            XCTAssertEqual(try WorldStatePage.decode(emptyRetained.encoded(), region: 1), emptyRetained)
            try moved.save(to: store, replacing: original)
            var restored = try XCTUnwrap(WorldStateGroup.load(from: store))
            try restored.transfer(entity: 9, from: 2, to: 1, cell: 1, observationSpace: 7)
            try restored.save(to: store, replacing: moved)
            let reopened = try XCTUnwrap(WorldStateGroup.load(from: store))
            XCTAssertEqual(reopened, restored)
            var page = try XCTUnwrap(reopened.pages[1])
            let current = try XCTUnwrap(page.actorStates[9]?.activity)
            XCTAssertEqual(current.step, stale.step)
            XCTAssertEqual(current.transferGeneration, 2)
            let before = page
            XCTAssertThrowsError(try page.advanceActivity(stale))
            XCTAssertThrowsError(try page.finishActivity(stale, relationship: 99))
            XCTAssertEqual(page, before)
            try page.finishActivity(current, relationship: 7)
            XCTAssertEqual(page.actorStates[9]?.relationships[8], 7)
            XCTAssertThrowsError(try page.finishActivity(current, relationship: 8))
            try Data([1]).write(to: dir.appendingPathComponent("checkpoint-1"))
            XCTAssertEqual(try WorldStateGroup.load(from: store), moved)
            try restored.save(to: store, replacing: moved)
            XCTAssertEqual(try WorldStateGroup.load(from: store), restored)
        }
    }

    func testActivityCallbackCannotReviveWhenRestoringIdenticalBytes() throws {
        try withStore { store, _ in
            var page = WorldStatePage(region: 1, tick: 5)
            try page.set(entity: 9, cell: 1, value: 0)
            let original = WorldStatePage.ActivityTimeline()
            XCTAssertThrowsError(try original.capture(for: 9, in: page))
            let legacy = try page.beginActivity(for: 9, id: 1, goal: 1, target: 8)
            XCTAssertThrowsError(try original.capture(for: 9, in: page))
            try page.finishActivity(legacy)
            try page.beginTransferProtectedActivity(for: 9, id: 2, goal: 1, target: 8)
            let old = try original.capture(for: 9, in: page)
            try page.save(to: store)
            var restored = try XCTUnwrap(WorldStatePage.load(from: store, region: 1))
            XCTAssertEqual(restored.encoded(), page.encoded())
            let current = WorldStatePage.ActivityTimeline()
            XCTAssertThrowsError(try current.advance(old, in: &restored))
            XCTAssertThrowsError(try current.finish(old, in: &restored, relationship: 99))
            XCTAssertEqual(restored, page)
            let first = try current.capture(for: 9, in: restored)
            let next = try current.advance(first, in: &restored)
            XCTAssertThrowsError(try current.finish(first, in: &restored, relationship: 99))
            try current.finish(next, in: &restored, relationship: 7)
            XCTAssertThrowsError(try current.finish(next, in: &restored, relationship: 99))
            XCTAssertEqual(restored.actorStates[9]?.relationships, [8: 7])
        }
    }

    func testLegacyActivityStillRequiresCallbackCancellation() throws {
        var a = WorldStatePage(region: 1, tick: 0)
        try a.set(entity: 1, cell: 1, value: 0)
        let old = try a.beginActivity(for: 1, id: 1, goal: 1, target: 2)
        var group = try WorldStateGroup([a, WorldStatePage(region: 2, tick: 0)])
        try group.transfer(entity: 1, from: 1, to: 2, cell: 2, observationSpace: 1)
        try group.transfer(entity: 1, from: 2, to: 1, cell: 1, observationSpace: 1)
        XCTAssertEqual(group.pages[1]?.actorStates[1]?.activity, old)
        XCTAssertTrue(try XCTUnwrap(group.pages[1]).encoded().starts(with: Data("AEGWLD04".utf8)))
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

extension WorldStateGroupTests {
    func testQuantizedMotionAndClockIdentity() throws {
        let layout = StreetLayout(footprint: Bounds([-100, 199900], [100, 200100]), buildings: [],
                                  playerStart: [0, 200002.5], carStart: [0, 200000], goal: [0, 199980])
        let clock = try XCTUnwrap(FixedStepClock.Configuration(stepIntervalSeconds: 0.0465,
            maximumElapsedPerAdvance: 0.1, maximumStepsPerAdvance: 3))
        let runtime = EngineRuntime(configuration: try XCTUnwrap(EngineConfiguration(
            fixedStepClock: clock, maximumOwnedResources: 1)))
        try runtime.start()
        var source = try XCTUnwrap(StreetSimulation(layout: layout, runtime: runtime))
        source.advance(elapsed: 0.0465, controls: Controls(interact: true))
        for _ in 0..<60 { source.advance(elapsed: 0.0465, controls: Controls(throttle: 1)) }
        XCTAssertGreaterThan(source.snapshot.speed, 20.1)
        XCTAssertTrue(source.snapshot.goalReached)
        let bytes = try source.checkpoint(contentID: 3, tick: 61)
        var wrong = StreetSimulation(layout: layout)
        XCTAssertThrowsError(try wrong.restoreCheckpoint(bytes, contentID: 3, tick: 61))
        var restored = try XCTUnwrap(StreetSimulation(layout: layout, runtime: runtime))
        try restored.restoreCheckpoint(bytes, contentID: 3, tick: 61)
        XCTAssertEqual(restored.snapshot, source.snapshot)
    }

    func testFirstUpgradeRecoveryRequiresExplicitMigration() throws {
        try withStore { store, dir in
            let legacy = try fixture()
            try legacy.save(to: store, replacing: nil)
            let upgraded = try WorldStateGroup(Array(legacy.pages.values), simulation: Data([1]))
            let validate: (Data, WorldStateGroup) throws -> Void = { data, _ in
                guard data == Data([1]) else { throw WorldStateGroup.Failure.invalid }
            }
            XCTAssertThrowsError(try upgraded.save(to: store, replacing: legacy, validatingSimulation: validate) {
                throw POSIXError(.ENOSPC)
            })
            XCTAssertEqual(try WorldStateGroup.load(from: store), legacy)
            try upgraded.save(to: store, replacing: legacy, validatingSimulation: validate)
            try Data([1]).write(to: dir.appendingPathComponent("checkpoint-0"))
            XCTAssertThrowsError(try WorldStateGroup.loadSimulation(from: store, validatingSimulation: validate))
            XCTAssertEqual(try WorldStateGroup.load(from: store), legacy)
            try upgraded.save(to: store, replacing: legacy, validatingSimulation: validate)
            XCTAssertEqual(try WorldStateGroup.loadSimulation(from: store, validatingSimulation: validate), upgraded)
        }
    }

    func testSimulationAndOwnerRecoverTheSameGeneration() throws {
        let step = StreetSimulation.fixedStep
        var live = StreetSimulation()
        for _ in 0..<45 { live.advance(elapsed: step, controls: Controls(throttle: 1)) }
        live.advance(elapsed: step / 2, controls: Controls(interact: true))
        let half = try live.checkpoint(contentID: 12, tick: 45)
        let west = WorldStatePage(region: 1, tick: 45)
        var east = WorldStatePage(region: 2, tick: 45)
        try east.set(entity: 1, cell: 1, value: 0)
        let initial = try WorldStateGroup([west, east], simulation: half)
        func validate(_ bytes: Data, _ group: WorldStateGroup) throws {
            var probe = StreetSimulation()
            try probe.restoreCheckpoint(bytes, contentID: 12, tick: try XCTUnwrap(group.pages[1]?.tick))
            guard probe.snapshot.driving == (group.pages[1]?.deltas[1] != nil)
            else { throw WorldStateGroup.Failure.invalid }
        }
        live.advance(elapsed: step / 2, controls: Controls(interact: true))
        XCTAssertTrue(live.snapshot.driving)
        var a = west
        try a.advance(to: 46, maximumEvents: 1) { _, _ in 0 }
        try east.advance(to: 46, maximumEvents: 1) { _, _ in 0 }
        let held = try live.checkpoint(contentID: 12, tick: 46)
        var next = try WorldStateGroup([a, east], simulation: held)
        try withStore { store, dir in
            let legacy = try WorldStateGroup([a, east])
            XCTAssertThrowsError(try initial.save(to: store, replacing: nil))
            try initial.save(to: store, replacing: nil, validatingSimulation: validate)
            XCTAssertThrowsError(try WorldStateGroup.load(from: store))
            XCTAssertThrowsError(try next.save(to: store, replacing: initial, validatingSimulation: validate))
            try next.transfer(entity: 1, from: 2, to: 1, cell: 2, observationSpace: 1)
            XCTAssertThrowsError(try next.save(to: store, replacing: initial, validatingSimulation: validate) {
                throw POSIXError(.ENOSPC)
            })
            XCTAssertEqual(try WorldStateGroup.loadSimulation(from: store, validatingSimulation: validate), initial)
            try next.save(to: store, replacing: initial, validatingSimulation: validate)
            XCTAssertThrowsError(try legacy.save(to: store, replacing: next))
            XCTAssertEqual(try WorldStateGroup.loadSimulation(from: store, validatingSimulation: validate), next)
            var restarted = StreetSimulation()
            try restarted.restoreCheckpoint(held, contentID: 12, tick: 46)
            try Data([1]).write(to: dir.appendingPathComponent("checkpoint-0"))
            let recovered = try XCTUnwrap(WorldStateGroup.loadSimulation(from: store, validatingSimulation: validate))
            XCTAssertEqual(recovered, initial)
            var rollback = StreetSimulation()
            try rollback.restoreCheckpoint(try XCTUnwrap(recovered.simulation), contentID: 12, tick: 45)
            rollback.advance(elapsed: step / 2, controls: Controls(interact: true))
            XCTAssertEqual(try rollback.checkpoint(contentID: 12, tick: 46), held)
            for i in 0..<180 {
                let controls = Controls(throttle: 1, steer: i < 50 ? 0.1 : 0, interact: i < 5)
                live.advance(elapsed: step, controls: controls)
                restarted.advance(elapsed: step, controls: controls)
                rollback.advance(elapsed: step, controls: controls)
                XCTAssertTrue(live.snapshot.driving)
                XCTAssertEqual(restarted.snapshot, live.snapshot)
                XCTAssertEqual(rollback.snapshot, live.snapshot)
            }
            XCTAssertGreaterThan(live.snapshot.speed, 1)
        }
    }

    func testSimulationBoundsMigrationAndInvalidRecords() throws {
        var sim = StreetSimulation()
        let valid = try sim.checkpoint(contentID: 2, tick: 0)
        XCTAssertEqual(valid.count, 88)
        var cases = [Data(valid.dropLast()), valid + Data([0])]
        for index in [0, 15, 23, 24, 32, 40, 48, 56, 60, 64, 68, 72, 76, 80, 84, 85, 86, 87] {
            var bad = valid
            bad[index] = 255
            cases.append(bad)
        }
        for bad in cases {
            XCTAssertThrowsError(try sim.restoreCheckpoint(bad, contentID: 2, tick: 0))
            XCTAssertEqual(try sim.checkpoint(contentID: 2, tick: 0), valid)
        }
        try sim.restoreCheckpoint((Data([0]) + valid).dropFirst(), contentID: 2, tick: 0)
        let a = WorldStatePage(region: 1, tick: 0)
        var b = WorldStatePage(region: 2, tick: 0)
        XCTAssertThrowsError(try WorldStateGroup([a, b], simulation: Data()))
        XCTAssertThrowsError(try WorldStateGroup([a, b], simulation: Data(count: 65537)))
        try withStore { store, _ in
            let legacy = try WorldStateGroup([a, b])
            try legacy.save(to: store, replacing: nil)
            XCTAssertThrowsError(try WorldStateGroup.loadSimulation(from: store) { _, _ in })
            let slice = (Data(count: 100_000) + valid).suffix(valid.count)
            let current = try WorldStateGroup([a, b], simulation: slice)
            XCTAssertEqual(current.simulation?.startIndex, 0)
            XCTAssertEqual(current.simulation, valid)
            let huge = try WorldStateGroup([a, b], simulation: Data(count: 65536))
            XCTAssertThrowsError(try huge.save(to: store, replacing: legacy, validatingSimulation: { _, _ in }))
            XCTAssertEqual(try WorldStateGroup.load(from: store), legacy)
            func check(_ data: Data, _: WorldStateGroup) throws {
                XCTAssertEqual(data.startIndex, 0)
                var probe = StreetSimulation()
                try probe.restoreCheckpoint(data, contentID: 2, tick: 0)
            }
            try current.save(to: store, replacing: legacy, validatingSimulation: check)
            XCTAssertEqual(try WorldStateGroup.loadSimulation(from: store, validatingSimulation: check), current)
            var invalid = try XCTUnwrap(store.load())
            invalid.removeLast()
            try store.save(invalid, validate: { _ in })
            XCTAssertThrowsError(try WorldStateGroup.loadSimulation(from: store, validatingSimulation: check))
            XCTAssertEqual(try store.load(), invalid)
        }
        try b.set(entity: 1, cell: 1, value: 0)
        for id in 1...2 { try b.enqueue(id: UInt64(id), tick: 1, entity: 1, value: 0) }
        try b.advance(to: 1, maximumEvents: 1) { _, _ in 0 }
        XCTAssertThrowsError(try WorldStateGroup([a, b], simulation: valid))
        XCTAssertThrowsError(try WorldStateGroup([WorldStatePage(region: 1, tick: 1), b], simulation: valid))
    }
}
