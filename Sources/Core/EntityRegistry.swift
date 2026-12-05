import Foundation

/// A registry-local identity. Slot and generation can be compared in a replay trace.
/// A handle from an earlier registry cannot be used to address the replay.
struct EntityHandle: Hashable, Sendable {
    fileprivate let registryID: UUID
    let slot: Int
    let generation: UInt64
}

enum DeferredEntityMutationError: Error, Equatable, Sendable {
    case invalidEntity
    case capacityReached(limit: Int)
}

enum DeferredEntityMutationResult: Equatable, Sendable {
    case destroyed
    case staleTarget
}

/// Single-owner, synchronous identity store for the Core prototype.
/// Creation, validation, and destruction use constant work after initialization.
final class EntityRegistry {
    static let maximumCapacity = 10_000
    static let maximumSupportedDeferredMutationCount = 10_000

    private struct Slot {
        var generation: UInt64 = 1
        var isLive = true
    }

    let capacity: Int
    let maximumDeferredMutationCount: Int
    private(set) var count = 0
    var deferredMutationCount: Int { deferredDestructions.count }
    private let id = UUID()
    private var slots: [Slot] = []
    private var freeSlots: [Int] = []
    private var deferredDestructions: [EntityHandle] = []

    init?(capacity: Int,
          maximumDeferredMutationCount: Int = EntityRegistry.maximumSupportedDeferredMutationCount) {
        guard (1...Self.maximumCapacity).contains(capacity),
              (1...Self.maximumSupportedDeferredMutationCount).contains(maximumDeferredMutationCount)
        else { return nil }
        self.capacity = capacity
        self.maximumDeferredMutationCount = maximumDeferredMutationCount
        slots.reserveCapacity(capacity)
        freeSlots.reserveCapacity(capacity)
        deferredDestructions.reserveCapacity(maximumDeferredMutationCount)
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

    /// Queues destruction for the next explicit drain, preserving insertion order.
    /// The target must be live when queued. It is checked again when the queue is drained.
    func enqueueDestroy(_ entity: EntityHandle) throws {
        guard contains(entity) else { throw DeferredEntityMutationError.invalidEntity }
        guard deferredDestructions.count < maximumDeferredMutationCount else {
            throw DeferredEntityMutationError.capacityReached(limit: maximumDeferredMutationCount)
        }
        deferredDestructions.append(entity)
    }

    /// Applies every queued command in FIFO order. Each command performs bounded registry work.
    /// The registry is single-owner and invokes no user code during this drain.
    func applyDeferredMutations() -> [DeferredEntityMutationResult] {
        let batch = deferredDestructions
        deferredDestructions.removeAll(keepingCapacity: true)

        var results: [DeferredEntityMutationResult] = []
        results.reserveCapacity(batch.count)
        for entity in batch {
            results.append(destroy(entity) ? .destroyed : .staleTarget)
        }
        return results
    }

    /// Cancels every pending command without changing entity state.
    @discardableResult
    func cancelDeferredMutations() -> Int {
        let cancelledCount = deferredDestructions.count
        deferredDestructions.removeAll(keepingCapacity: true)
        return cancelledCount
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
