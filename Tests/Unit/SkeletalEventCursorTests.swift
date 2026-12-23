import AegisCore
import AegisAssets
import Foundation
import XCTest

final class SkeletalEventCursorTests: XCTestCase {
    typealias Marker = SkeletalEventCursor.Marker
    let track = [Marker(tick: 2, id: 1), Marker(tick: 4, id: 1), Marker(tick: 4, id: 2)]

    func testBoundaryAndCatchUpDoNotRepeatDuringRollbackOrSeek() throws {
        var cursor = try XCTUnwrap(SkeletalEventCursor(markers: track, duration: 4, looping: true, maximumDeliveries: 6))
        XCTAssertEqual(cursor.advance(through: 8), track + track.map { Marker(tick: $0.tick + 4, id: $0.id) })
        cursor.seek(to: 3)
        XCTAssertEqual(cursor.advance(through: 3), [])
        XCTAssertEqual(cursor.advance(through: 8), [])
        cursor.seek(to: 12)
        XCTAssertEqual(cursor.advance(through: 14), [Marker(tick: 14, id: 1)])
        cursor.reset()
        XCTAssertEqual(cursor.advance(through: 4), track)
    }

    func testExcessWorkRejectsWholeIntervalAndRecoversNearIntegerLimit() throws {
        var cursor = try XCTUnwrap(SkeletalEventCursor(markers: track, duration: 4, looping: true, maximumDeliveries: 2))
        XCTAssertNil(cursor.advance(through: .max))
        XCTAssertEqual(cursor.consumedThrough, 0)
        XCTAssertEqual(cursor.advance(through: 2), [track[0]])
        XCTAssertEqual(cursor.advance(through: 4), Array(track.suffix(2)))
        cursor.seek(to: UInt64.max - 3)
        XCTAssertEqual(cursor.advance(through: .max), [Marker(tick: UInt64.max - 1, id: 1)])
        var extreme = try XCTUnwrap(SkeletalEventCursor(markers: [Marker(tick: .max, id: 0)],
                                                         duration: .max, looping: true, maximumDeliveries: 1))
        XCTAssertEqual(extreme.advance(through: .max), [Marker(tick: .max, id: 0)])
    }

    func testInteractionReplayAcrossLoopRollbackAndInterruptedDelivery() throws {
        // Accepted effects from the rig course, independent of render cadence.
        let ticks: [UInt64] = [62, 94, 126, 158, 190, 222, 278, 310, 370, 416, 461, 512, 544]
        let ids: [UInt32] = [1, 2, 1, 2, 1, 2, 1, 2, 3, 4, 5, 1, 2]
        let cycle = zip(ticks, ids).map { Marker(tick: $0, id: $1) }
        var cursor = try XCTUnwrap(SkeletalEventCursor(markers: cycle, duration: 576,
                                                       looping: true, maximumDeliveries: 16))
        XCTAssertNil(cursor.advance(through: 1152))
        XCTAssertEqual(cursor.consumedThrough, 0)
        var effects = try XCTUnwrap(cursor.advance(through: 461))
        cursor.seek(to: 360)
        for tick: UInt64 in [369, 370, 416, 461, 461, 576, 638, 1152] {
            effects += try XCTUnwrap(cursor.advance(through: tick))
        }
        XCTAssertEqual(effects, cycle + cycle.map { Marker(tick: $0.tick + 576, id: $0.id) })
        cursor.reset()
        cursor.seek(to: 416)
        XCTAssertEqual(cursor.advance(through: 461), [Marker(tick: 461, id: 5)])
    }

    func testAdmissionAndOneShot() throws {
        for invalid in [[], [track[0], track[0]], Array(track.reversed()), [Marker(tick: 0, id: 0)],
                        [Marker(tick: 5, id: 0)], Array(repeating: track[0], count: 4097)] {
            XCTAssertNil(SkeletalEventCursor(markers: invalid, duration: 4, looping: false, maximumDeliveries: 6))
        }
        for limit in [0, 1, 4097] {
            XCTAssertNil(SkeletalEventCursor(markers: track, duration: 4, looping: false, maximumDeliveries: limit))
        }
        var cursor = try XCTUnwrap(SkeletalEventCursor(markers: track, duration: 4, looping: false, maximumDeliveries: 3))
        XCTAssertEqual(cursor.advance(through: 5), track)
        XCTAssertEqual(cursor.advance(through: .max), [])
    }

    func testCheckpointBindsTrackLifetimeAndCannotRewind() throws {
        var cursor = try XCTUnwrap(SkeletalEventCursor(markers: track, duration: 4, looping: true, maximumDeliveries: 6))
        XCTAssertEqual(cursor.advance(through: 6)?.count, 4)
        let record = try cursor.checkpoint(contentID: 8, lifetimeID: 9, maximumMarkers: 3)
        XCTAssertEqual(record.count, 96)
        var resumed = try XCTUnwrap(SkeletalEventCursor(markers: track, duration: 4, looping: true, maximumDeliveries: 6))
        try resumed.restoreCheckpoint((Data([1]) + record).dropFirst(), contentID: 8, lifetimeID: 9,
                                      committedThrough: 6, maximumMarkers: 3)
        XCTAssertEqual(resumed.advance(through: 6), [])
        XCTAssertEqual(resumed.advance(through: 8), cursor.advance(through: 8))
        XCTAssertThrowsError(try resumed.restoreCheckpoint(record, contentID: 8, lifetimeID: 9,
                                                             committedThrough: 6, maximumMarkers: 3)) {
            XCTAssertEqual($0 as? SkeletalEventCursor.CheckpointError, .regression)
        }
        XCTAssertEqual(resumed.consumedThrough, 8)
        for (content, lifetime, tick): (UInt64, UInt64, UInt64) in [(0, 9, 6), (10, 9, 6), (8, 0, 6), (8, 10, 6), (8, 9, 7)] {
            var candidate = try XCTUnwrap(SkeletalEventCursor(markers: track, duration: 4, looping: true, maximumDeliveries: 6))
            XCTAssertThrowsError(try candidate.restoreCheckpoint(record, contentID: content, lifetimeID: lifetime,
                                                                 committedThrough: tick, maximumMarkers: 3))
            XCTAssertEqual(candidate.consumedThrough, 0)
        }
        for candidate in [
            SkeletalEventCursor(markers: track, duration: 5, looping: true, maximumDeliveries: 6),
            SkeletalEventCursor(markers: track, duration: 4, looping: false, maximumDeliveries: 6),
            SkeletalEventCursor(markers: track, duration: 4, looping: true, maximumDeliveries: 5),
            SkeletalEventCursor(markers: [Marker(tick: 2, id: 7)] + Array(track.suffix(2)),
                                duration: 4, looping: true, maximumDeliveries: 6)
        ] {
            var candidate = try XCTUnwrap(candidate)
            XCTAssertThrowsError(try candidate.restoreCheckpoint(record, contentID: 8, lifetimeID: 9,
                                                                 committedThrough: 6, maximumMarkers: 3))
            XCTAssertEqual(candidate.consumedThrough, 0)
        }
        XCTAssertThrowsError(try cursor.checkpoint(contentID: 8, lifetimeID: 9, maximumMarkers: 2))
        var damaged = record
        damaged[damaged.index(before: damaged.endIndex)] ^= 1
        var fresh = try XCTUnwrap(SkeletalEventCursor(markers: track, duration: 4, looping: true, maximumDeliveries: 6))
        for invalid in [Data(record.dropLast()), record + Data([0])] {
            XCTAssertThrowsError(try fresh.restoreCheckpoint(invalid, contentID: 8, lifetimeID: 9,
                                                             committedThrough: 6, maximumMarkers: 3))
        }
        XCTAssertThrowsError(try fresh.restoreCheckpoint(record, contentID: 8, lifetimeID: 9,
                                                         committedThrough: 6, maximumMarkers: 2))
        XCTAssertThrowsError(try fresh.restoreCheckpoint(damaged, contentID: 8, lifetimeID: 9,
                                                        committedThrough: 6, maximumMarkers: 3))
        XCTAssertEqual(fresh.consumedThrough, 0)
        cursor.seek(to: .max)
        let extreme = try cursor.checkpoint(contentID: 8, lifetimeID: 9, maximumMarkers: 3)
        try fresh.restoreCheckpoint(extreme, contentID: 8, lifetimeID: 9, committedThrough: .max, maximumMarkers: 3)
        XCTAssertEqual(fresh.advance(through: .max), [])
    }

    func testAtomicEffectStateRecoveryAndRetry() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try CheckpointStore(directory: directory)
        func cursor() throws -> SkeletalEventCursor {
            try XCTUnwrap(SkeletalEventCursor(markers: track, duration: 4, looping: true, maximumDeliveries: 6))
        }
        func validate(_ data: Data, _ group: WorldStateGroup) throws {
            guard let page = group.pages[1], let value = page.deltas[1]?.value else { throw WorldStateGroup.Failure.invalid }
            var expected = try cursor()
            let markers = try XCTUnwrap(expected.advance(through: page.tick))
            guard value == Int64(markers.count) else { throw WorldStateGroup.Failure.invalid }
            var restored = try cursor()
            try restored.restoreCheckpoint(data, contentID: 8, lifetimeID: 9,
                                           committedThrough: page.tick, maximumMarkers: 3)
        }
        var accepted = try cursor()
        var page = WorldStatePage(region: 1, tick: 0)
        try page.set(entity: 1, cell: 1, value: 0)
        let other = WorldStatePage(region: 2, tick: 0)
        let initial = try WorldStateGroup([page, other], simulation: accepted.checkpoint(contentID: 8, lifetimeID: 9, maximumMarkers: 3))
        try initial.save(to: store, replacing: nil, validatingSimulation: validate)
        var proposed = accepted
        let emitted = try XCTUnwrap(proposed.advance(through: 2))
        var nextPage = page, nextOther = other
        try nextPage.advance(to: 2, maximumEvents: 1) { _, value in value }
        try nextOther.advance(to: 2, maximumEvents: 1) { _, value in value }
        try nextPage.set(entity: 1, cell: 1, value: Int64(emitted.count))
        let next = try WorldStateGroup([nextPage, nextOther], simulation: proposed.checkpoint(contentID: 8, lifetimeID: 9, maximumMarkers: 3))
        XCTAssertThrowsError(try validate(XCTUnwrap(initial.simulation), next))
        XCTAssertThrowsError(try validate(XCTUnwrap(next.simulation), initial))
        XCTAssertThrowsError(try next.save(to: store, replacing: initial, validatingSimulation: validate) { throw POSIXError(.ENOSPC) }) {
            XCTAssertEqual(($0 as? POSIXError)?.code, .ENOSPC)
        }
        XCTAssertEqual(accepted.consumedThrough, 0)
        XCTAssertEqual(try WorldStateGroup.loadSimulation(from: store, validatingSimulation: validate), initial)
        try next.save(to: store, replacing: initial, validatingSimulation: validate)
        accepted = proposed
        XCTAssertEqual(accepted.consumedThrough, 2)
        let reopened = try CheckpointStore(directory: directory)
        let committed = try XCTUnwrap(WorldStateGroup.loadSimulation(from: reopened, validatingSimulation: validate))
        XCTAssertEqual(committed, next)
        XCTAssertEqual(committed.pages[1]?.deltas[1]?.value, 1)
        var committedCursor = try cursor()
        try committedCursor.restoreCheckpoint(try XCTUnwrap(committed.simulation), contentID: 8, lifetimeID: 9,
                                               committedThrough: 2, maximumMarkers: 3)
        XCTAssertEqual(committedCursor.advance(through: 2), [])
        try Data([1]).write(to: directory.appendingPathComponent("checkpoint-0"))
        let recovered = try XCTUnwrap(WorldStateGroup.loadSimulation(from: store, validatingSimulation: validate))
        var restart = try cursor()
        try restart.restoreCheckpoint(try XCTUnwrap(recovered.simulation), contentID: 8, lifetimeID: 9,
                                      committedThrough: 0, maximumMarkers: 3)
        XCTAssertEqual(restart.advance(through: 2), emitted)
        XCTAssertEqual(restart.advance(through: 2), [])
        XCTAssertEqual(recovered.pages[1]?.deltas[1]?.value, 0)
    }
}
