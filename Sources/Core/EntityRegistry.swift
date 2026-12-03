import Foundation

/// A registry-local identity. Slot and generation can be compared in a replay trace.
/// A handle from an earlier registry cannot be used to address the replay.
struct EntityHandle: Hashable, Sendable {
    fileprivate let registryID: UUID
    let slot: Int
    let generation: UInt64
}

/// Single-owner, synchronous identity store for the Core prototype.
/// Creation, validation, and destruction use constant work after initialization.
final class EntityRegistry {
    static let maximumCapacity = 10_000

    private struct Slot {
        var generation: UInt64 = 1
        var isLive = true
    }

    let capacity: Int
    private(set) var count = 0
    private let id = UUID()
    private var slots: [Slot] = []
    private var freeSlots: [Int] = []

    init?(capacity: Int) {
        guard (1...Self.maximumCapacity).contains(capacity) else { return nil }
        self.capacity = capacity
        slots.reserveCapacity(capacity)
        freeSlots.reserveCapacity(capacity)
    }

    /// Reuses the most recently freed slot before extending the table.
    func create() -> EntityHandle? {
        let index: Int
        if let available = freeSlots.popLast() {
            index = available
            slots[index].isLive = true
        } else {
            guard slots.count < capacity else { return nil }
            index = slots.count
            slots.append(Slot())
        }
        count += 1
        return handle(at: index)
    }

    func contains(_ entity: EntityHandle) -> Bool {
        entity.registryID == id && slots[entity.slot].isLive
            && slots[entity.slot].generation == entity.generation
    }

    @discardableResult
    func destroy(_ entity: EntityHandle) -> Bool {
        guard contains(entity) else { return false }
        let index = entity.slot
        slots[index].isLive = false
        count -= 1
        // Retire an exhausted slot permanently so an old identity can never recur.
        if slots[index].generation < UInt64.max {
            slots[index].generation += 1
            freeSlots.append(index)
        }
        return true
    }

    /// Point-in-time snapshot in ascending slot order. Scans the allocated slots once.
    /// This is a registry inspection operation, outside the fixed-step hot path.
    func registeredHandles() -> [EntityHandle] {
        var handles: [EntityHandle] = []
        handles.reserveCapacity(count)
        for index in slots.indices where slots[index].isLive {
            handles.append(handle(at: index))
        }
        return handles
    }

    private func handle(at index: Int) -> EntityHandle {
        EntityHandle(registryID: id, slot: index, generation: slots[index].generation)
    }
}
