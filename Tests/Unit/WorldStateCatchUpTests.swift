import AegisAssets
import Foundation
import XCTest

final class WorldStateCatchUpTests: XCTestCase {
    private enum FixtureFailure: Error { case refused }

    private func group() throws -> WorldStateGroup {
        var a = WorldStatePage(region: 7, tick: 0)
        var b = WorldStatePage(region: 3, tick: 0)
        let idle = WorldStatePage(region: 9, tick: 0)
        try a.set(entity: 1, cell: 70, value: 0)
        try b.set(entity: 2, cell: 30, value: 0)
        try a.enqueue(id: 1, tick: 2, entity: 1, value: 2)
        try a.enqueue(id: 2, tick: 2, entity: 1, value: 3)
        try a.enqueue(id: 3, tick: 4, entity: 1, value: 4)
        try b.enqueue(id: 1, tick: 1, entity: 2, value: 1)
        try b.enqueue(id: 2, tick: 2, entity: 2, value: 2)
        try b.enqueue(id: 3, tick: 5, entity: 2, value: 5)
        return try WorldStateGroup([b,idle,a])
    }

    func testSharedBudgetStableGlobalOrderAndPartialReadiness() throws {
        let original = try group()
        var order = [String]()
        func reduce(region: UInt64, event: WorldStatePage.Event,
                    previous: WorldStatePage.Delta) -> WorldStatePage.Delta {
            order.append("\(region):\(event.id)") // synthetic call trace only
            return .init(cell: previous.cell + 1, value: previous.value + event.value)
        }
        let first = try WorldStateCatchUp.advance(original, regions: [9,7,3], to: 4,
                                                  maximumEvents: 3, apply: reduce)
        XCTAssertEqual(order, ["3:1","3:2","7:1"])
        XCTAssertEqual(first.appliedEvents, 3)
        XCTAssertEqual(first.regions.map(\.region), [3,7,9])
        XCTAssertEqual(first.regions.map(\.readyForActivation), [true,false,true])
        XCTAssertEqual(first.group.pages[7]?.tick, 2)
        XCTAssertEqual(first.group.pages[7]?.pending.first?.tick, 2)
        XCTAssertFalse(first.allReadyForActivation)
        XCTAssertEqual(first.group.pages[3]?.pending.map(\.id), [3]) // future
        XCTAssertEqual(original.pages[7]?.tick, 0)

        let deferred = try WorldStateCatchUp.advance(first.group, regions: [7,3,9], to: 4,
                                                     maximumEvents: 0, apply: reduce)
        XCTAssertEqual(deferred.appliedEvents, 0)
        XCTAssertEqual(deferred.group, first.group)
        let final = try WorldStateCatchUp.advance(deferred.group, regions: [7,3,9], to: 4,
                                                  maximumEvents: 2, apply: reduce)
        XCTAssertEqual(order, ["3:1","3:2","7:1","7:2","7:3"])
        XCTAssertTrue(final.allReadyForActivation)
        XCTAssertEqual(final.group.pages[7]?.deltas[1], .init(cell: 73, value: 9))
        XCTAssertEqual(final.group.pages[3]?.deltas[2], .init(cell: 32, value: 3))
        let continuous = try WorldStateCatchUp.advance(original, regions: [3,7,9], to: 4,
                                                       maximumEvents: 5) { _, event, previous in
            .init(cell: previous.cell + 1, value: previous.value + event.value)
        }
        XCTAssertEqual(continuous.group, final.group)
    }

    func testInvalidInputAndFailureRefuseEntireProposedBatch() throws {
        let original = try group()
        for selection: [UInt64] in [[],[3,3],[99]] {
            XCTAssertThrowsError(try WorldStateCatchUp.advance(original, regions: selection,
                to: 3, maximumEvents: 2) { _, _, previous in previous })
        }
        XCTAssertThrowsError(try WorldStateCatchUp.advance(original, regions: [3,7], to: 3,
            maximumEvents: WorldStatePage.maximumBatch + 1) { _, _, previous in previous })
        XCTAssertThrowsError(try WorldStateCatchUp.advance(original, regions: [3,7], to: 3,
            maximumEvents: 4) { region, _, previous in
                if region == 7 { throw FixtureFailure.refused }
                return .init(cell: previous.cell + 1, value: previous.value + 1)
        })
        XCTAssertEqual(original.pages[3]?.deltas[2]?.value, 0)
        XCTAssertEqual(original.pages[7]?.pending.count, 3)
        let ready = try WorldStateCatchUp.advance(original, regions: [3], to: 3,
                                                   maximumEvents: 2) { _, _, previous in previous }
        XCTAssertEqual(ready.group.pages[7], original.pages[7])
        XCTAssertThrowsError(try WorldStateCatchUp.advance(ready.group, regions: [3], to: 2,
            maximumEvents: 1) { _, _, previous in previous })
        let attached = try WorldStateGroup(Array(original.pages.values), simulation: Data([1]))
        XCTAssertThrowsError(try WorldStateCatchUp.advance(attached, regions: [3,7], to: 3,
            maximumEvents: 1) { _, _, previous in previous }) {
            XCTAssertEqual($0 as? WorldStateCatchUp.Failure, .attachedSimulation)
        }
    }

    func testPartialGroupReopensUsingExistingCheckpointContract() throws {
        let original = try group()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try CheckpointStore(directory: root)
        try original.save(to: store, replacing: nil)
        let partial = try WorldStateCatchUp.advance(original, regions: [7,3], to: 4,
            maximumEvents: 3) { _, event, previous in .init(cell: previous.cell, value: previous.value + event.value) }
        try partial.group.save(to: store, replacing: original)
        let reopenedStore = try CheckpointStore(directory: root)
        let reopened = try XCTUnwrap(WorldStateGroup.load(from: reopenedStore))
        XCTAssertEqual(reopened, partial.group)
        XCTAssertFalse(partial.allReadyForActivation)
        let resumed = try WorldStateCatchUp.advance(reopened, regions: [3,7], to: 4,
            maximumEvents: 2) { _, event, previous in .init(cell: previous.cell, value: previous.value + event.value) }
        XCTAssertTrue(resumed.allReadyForActivation)
        XCTAssertEqual(resumed.group.pages[7]?.deltas[1]?.value, 9)
        XCTAssertEqual(resumed.group.pages[3]?.deltas[2]?.value, 3)
        XCTAssertEqual(resumed.group.pages[9], original.pages[9])
        try resumed.group.save(to: reopenedStore, replacing: reopened)
        XCTAssertEqual(try WorldStateGroup.load(from: reopenedStore), resumed.group)
    }
}
