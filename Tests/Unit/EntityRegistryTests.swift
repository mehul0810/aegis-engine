import XCTest
@testable import AegisCore

final class EntityRegistryTests: XCTestCase {
    func testInvalidCapacityRejectedBeforeAllocation() {
        for capacity in [Int.min, -1, 0, EntityRegistry.maximumCapacity + 1, Int.max] {
            XCTAssertNil(EntityRegistry(capacity: capacity))
        }

        for queueCapacity in [Int.min, -1, 0,
                              EntityRegistry.maximumSupportedDeferredMutationCount + 1, Int.max] {
            XCTAssertNil(EntityRegistry(capacity: 1, maximumDeferredMutationCount: queueCapacity))
        }
    }

    func testStaleAndForeignHandlesCannotDestroyCurrentOccupant() throws {
        let registry = try XCTUnwrap(EntityRegistry(capacity: 1))
        let otherRegistry = try XCTUnwrap(EntityRegistry(capacity: 1))
        let other = try XCTUnwrap(otherRegistry.create())
        XCTAssertFalse(registry.contains(other)) // Even when this registry has no slots.
        let original = try XCTUnwrap(registry.create())
        XCTAssertNotEqual(original, other)
        XCTAssertFalse(registry.destroy(other))
        XCTAssertTrue(registry.contains(original))
        XCTAssertTrue(registry.destroy(original))
        XCTAssertFalse(registry.destroy(original))
        XCTAssertFalse(registry.contains(original))
        let replacement = try XCTUnwrap(registry.create())
        XCTAssertEqual(replacement.slot, original.slot)
        XCTAssertEqual(replacement.generation, original.generation + 1)
        XCTAssertFalse(registry.destroy(original))
        XCTAssertTrue(registry.contains(replacement))
        XCTAssertEqual(registry.count, 1)
        XCTAssertNil(registry.create())
        XCTAssertTrue(otherRegistry.contains(other))
    }

    func testSlotReuseAndSnapshotOrderReplayDeterministically() throws {
        for _ in 0..<2 {
            let registry = try XCTUnwrap(EntityRegistry(capacity: 4))
            let first = try (0..<4).map { _ in try XCTUnwrap(registry.create()) }
            let snapshot = registry.registeredHandles()
            XCTAssertEqual(snapshot, first)
            XCTAssertTrue(registry.destroy(first[1]))
            XCTAssertTrue(registry.destroy(first[3]))
            XCTAssertEqual(registry.registeredHandles(), [first[0], first[2]])
            let a = try XCTUnwrap(registry.create())
            let b = try XCTUnwrap(registry.create())
            XCTAssertEqual([a.slot, b.slot], [3, 1])
            let live = registry.registeredHandles()
            XCTAssertEqual(live, [first[0], b, first[2], a])
            XCTAssertEqual(live.map(\.slot), [0, 1, 2, 3])
            XCTAssertEqual(live.map(\.generation), [1, 2, 1, 2])
            XCTAssertEqual(snapshot, first)
        }
    }

    func testTenThousandRegisteredAtCapacityAcrossRepeatedChurn() throws {
        let capacity = 10_000
        let registry = try XCTUnwrap(EntityRegistry(capacity: capacity))
        var live = try (0..<capacity).map { _ in try XCTUnwrap(registry.create()) }
        for _ in 0..<3 {
            XCTAssertEqual(registry.count, capacity)
            XCTAssertNil(registry.create())
            XCTAssertEqual(registry.registeredHandles(), live)
            let removed = stride(from: 0, to: capacity, by: 2).map { live[$0] }
            for handle in removed {
                XCTAssertTrue(registry.destroy(handle))
            }
            XCTAssertEqual(registry.count, capacity / 2)
            for old in removed.reversed() {
                let replacement = try XCTUnwrap(registry.create())
                XCTAssertEqual(replacement.slot, old.slot)
                XCTAssertFalse(registry.contains(old))
                live[old.slot] = replacement
            }
        }
        XCTAssertEqual(registry.registeredHandles(), live)
        for handle in live {
            XCTAssertTrue(registry.destroy(handle))
        }
        XCTAssertEqual(registry.count, 0)
        XCTAssertTrue(registry.registeredHandles().isEmpty)
    }

    func testDeferredDestructionResultsFollowFIFOOrderOnReplay() throws {
        var replayResults: [[DeferredEntityMutationResult]] = []
        for _ in 0..<2 {
            let registry = try XCTUnwrap(EntityRegistry(capacity: 3, maximumDeferredMutationCount: 3))
            let first = try XCTUnwrap(registry.create())
            let second = try XCTUnwrap(registry.create())
            let third = try XCTUnwrap(registry.create())

            try registry.enqueueDestroy(first)
            try registry.enqueueDestroy(first)
            try registry.enqueueDestroy(second)
            XCTAssertEqual(registry.deferredMutationCount, 3)
            let results = registry.applyDeferredMutations()
            XCTAssertEqual(results, [.destroyed, .staleTarget, .destroyed])
            XCTAssertEqual(registry.registeredHandles(), [third])
            XCTAssertEqual(registry.deferredMutationCount, 0)
            replayResults.append(results)
        }
        XCTAssertEqual(replayResults[0], replayResults[1])
    }

    func testDeferredQueueRejectsInvalidTargetsAndCapacityOverflow() throws {
        let registry = try XCTUnwrap(EntityRegistry(capacity: 3, maximumDeferredMutationCount: 2))
        let foreignRegistry = try XCTUnwrap(EntityRegistry(capacity: 1))
        let foreign = try XCTUnwrap(foreignRegistry.create())
        let first = try XCTUnwrap(registry.create())
        let second = try XCTUnwrap(registry.create())
        let third = try XCTUnwrap(registry.create())

        XCTAssertThrowsError(try registry.enqueueDestroy(foreign)) { error in
            XCTAssertEqual(error as? DeferredEntityMutationError, .invalidEntity)
        }
        XCTAssertTrue(registry.destroy(first))
        XCTAssertThrowsError(try registry.enqueueDestroy(first)) { error in
            XCTAssertEqual(error as? DeferredEntityMutationError, .invalidEntity)
        }
        try registry.enqueueDestroy(second)
        try registry.enqueueDestroy(third)
        XCTAssertThrowsError(try registry.enqueueDestroy(second)) { error in
            XCTAssertEqual(error as? DeferredEntityMutationError, .capacityReached(limit: 2))
        }
        XCTAssertEqual(registry.deferredMutationCount, 2)
        XCTAssertTrue(registry.contains(second))
        XCTAssertTrue(registry.contains(third))
        XCTAssertEqual(registry.applyDeferredMutations(), [.destroyed, .destroyed])
        XCTAssertEqual(registry.count, 0)
    }

    func testDeferredQueueHonorsMaximumSupportedCapacity() throws {
        let capacity = EntityRegistry.maximumSupportedDeferredMutationCount
        let registry = try XCTUnwrap(EntityRegistry(capacity: 1,
                                                   maximumDeferredMutationCount: capacity))
        let entity = try XCTUnwrap(registry.create())

        for _ in 0..<capacity {
            try registry.enqueueDestroy(entity)
        }
        XCTAssertThrowsError(try registry.enqueueDestroy(entity)) { error in
            XCTAssertEqual(error as? DeferredEntityMutationError, .capacityReached(limit: capacity))
        }
        XCTAssertEqual(registry.deferredMutationCount, capacity)

        let results = registry.applyDeferredMutations()
        XCTAssertEqual(results.count, capacity)
        XCTAssertEqual(results.first, .destroyed)
        XCTAssertEqual(results.dropFirst().first, .staleTarget)
        XCTAssertTrue(results.dropFirst().allSatisfy { $0 == .staleTarget })
        XCTAssertEqual(registry.count, 0)
    }

    func testCancellationClearsQueueAndStaleQueuedTargetCannotDestroyReplacement() throws {
        let registry = try XCTUnwrap(EntityRegistry(capacity: 2, maximumDeferredMutationCount: 2))
        let original = try XCTUnwrap(registry.create())
        let other = try XCTUnwrap(registry.create())

        try registry.enqueueDestroy(original)
        try registry.enqueueDestroy(other)
        XCTAssertEqual(registry.cancelDeferredMutations(), 2)
        XCTAssertEqual(registry.cancelDeferredMutations(), 0)
        XCTAssertEqual(registry.applyDeferredMutations(), [])
        XCTAssertTrue(registry.contains(original))
        XCTAssertTrue(registry.contains(other))

        try registry.enqueueDestroy(original)
        XCTAssertTrue(registry.destroy(original))
        let replacement = try XCTUnwrap(registry.create())
        XCTAssertEqual(replacement.slot, original.slot)
        XCTAssertFalse(registry.contains(original))
        XCTAssertEqual(registry.applyDeferredMutations(), [.staleTarget])
        XCTAssertTrue(registry.contains(replacement))
        XCTAssertEqual(registry.count, 2)
    }
}
