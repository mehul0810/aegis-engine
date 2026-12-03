import XCTest
@testable import AegisCore

final class EntityRegistryTests: XCTestCase {
    func testInvalidCapacityRejectedBeforeAllocation() {
        for capacity in [Int.min, -1, 0, EntityRegistry.maximumCapacity + 1, Int.max] {
            XCTAssertNil(EntityRegistry(capacity: capacity))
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
}
