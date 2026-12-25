import Foundation

/// A registry-owned identity. A handle cannot be used in another simulation or after reuse.
public struct SimulationEntity: Hashable, Sendable {
    fileprivate let handle: EntityHandle
}

/// An experimental, synchronous fixed-tick entity store. The game owns its clock, cells,
/// physics, streaming decisions and state outside these three components. All calls must be
/// serialized by the owner. Each store has a finite capacity, not a world-wide entity limit.
public final class EntitySimulation {
    public enum Error: Swift.Error, Equatable {
        case invalidConfiguration, capacityReached, invalidEntity, mutationQueueFull
        case reentrantCall, tooManyCells, duplicateCell, tooManyCandidates, tooManyMutations
        case duplicateMutation, invalidTickInterval, invalidLocalFrame, positionOutsideLocalFrame
        case tickCounterExhausted, invalidQueryOwner
    }

    public enum Activation: Equatable, Sendable { case active, dormant }
    public enum DeferredResult: Equatable, Sendable { case destroyed, staleTarget }

    /// Cell identifiers are opaque and supplied by the game. Pose positions are absolute metres.
    public struct State: Equatable, Sendable {
        public let pose: SceneRenderPose
        public let cell: UInt64
        public let activation: Activation
        public init(pose: SceneRenderPose, cell: UInt64, activation: Activation) {
            self.pose = pose
            self.cell = cell
            self.activation = activation
        }
    }

    public struct ActiveEntity: Equatable, Sendable {
        public let entity: SimulationEntity
        public let state: State
        /// Position in the local frame selected for this tick.
        public let localPosition: SIMD3<Float>
    }

    public enum Mutation: Sendable {
        case set(SimulationEntity, State)
        case destroy(SimulationEntity)
        fileprivate var entity: SimulationEntity {
            switch self {
            case let .set(entity, _), let .destroy(entity): entity
            }
        }
    }

    public struct Tick: Sendable {
        public let index: UInt64
        public let seconds: Double
        public let candidatesExamined: Int
        public let activeEntities: [ActiveEntity]
        fileprivate let ownerID: UUID
        package let detailAttemptID: UInt64
    }

    public struct TickResult: Sendable {
        public let tick: Tick
        /// Deferred destroys are applied in queue order after the mutation batch.
        public let deferredResults: [DeferredResult]
    }

    public static var maximumStoreCapacity: Int { EntityRegistry.maximumCapacity }
    public let maximumCellsPerTick: Int
    public let maximumCandidatesPerTick: Int
    public let maximumMutationsPerTick: Int
    public var count: Int { registry.count }
    public var queuedDestructionCount: Int { registry.deferredMutationCount }
    public private(set) var completedTicks: UInt64 = 0
    private let queryOwnerID = UUID()
    private let registry: EntityRegistry
    private var stepping = false
    private var currentDetailAttempt: UInt64?
    private var lastAcceptedDetailAttempt: UInt64?
    private var detailAttemptCounter: UInt64 = 0

    public init(capacity: Int, maximumCellsPerTick: Int, maximumCandidatesPerTick: Int,
                maximumMutationsPerTick: Int, maximumQueuedDestructions: Int) throws {
        guard (1...EntityRegistry.maximumCapacity).contains(capacity),
              (1...EntityRegistry.maximumCapacity).contains(maximumCellsPerTick),
              (1...capacity).contains(maximumCandidatesPerTick),
              (1...capacity).contains(maximumMutationsPerTick),
              let registry = EntityRegistry(capacity: capacity,
                                            maximumDeferredMutationCount: maximumQueuedDestructions) else {
            throw Error.invalidConfiguration
        }
        self.registry = registry
        self.maximumCellsPerTick = maximumCellsPerTick
        self.maximumCandidatesPerTick = maximumCandidatesPerTick
        self.maximumMutationsPerTick = maximumMutationsPerTick
    }

    public func create(_ state: State) throws -> SimulationEntity {
        guard !stepping else { throw Error.reentrantCall }
        guard let handle = registry.create() else { throw Error.capacityReached }
        set(state, for: handle)
        return SimulationEntity(handle: handle)
    }

    public func destroy(_ entity: SimulationEntity) throws {
        guard !stepping else { throw Error.reentrantCall }
        guard registry.destroy(entity.handle) else { throw Error.invalidEntity }
    }

    /// A queued target is checked again after the next successful tick's mutation batch.
    public func enqueueDestroy(_ entity: SimulationEntity) throws {
        guard !stepping else { throw Error.reentrantCall }
        do { try registry.enqueueDestroy(entity.handle) }
        catch DeferredEntityMutationError.invalidEntity { throw Error.invalidEntity }
        catch { throw Error.mutationQueueFull }
    }

    @discardableResult
    public func cancelQueuedDestructions() throws -> Int {
        guard !stepping else { throw Error.reentrantCall }
        return registry.cancelDeferredMutations()
    }

    /// Performs one game-selected fixed step. Invoke once for each step returned by
    /// `FixedStepClock.advance`. Cells are visited in caller order and entities in slot order.
    /// All cells, local conversions and proposed mutations are validated before state changes.
    /// A thrown callback or validation failure leaves the store and deferred queue unchanged.
    /// Do not call back into this simulation during `update`.
    @discardableResult
    public func tick(seconds: Double, activeCells: [UInt64], origin: WorldPosition,
                     maximumAxisOffsetMeters: Double,
                     update: (Tick) throws -> [Mutation]) throws -> TickResult {
        guard !stepping else { throw Error.reentrantCall }
        guard seconds.isFinite, seconds > 0 else { throw Error.invalidTickInterval }
        guard maximumAxisOffsetMeters.isFinite, maximumAxisOffsetMeters > 0,
              maximumAxisOffsetMeters <= Double(Float.greatestFiniteMagnitude) else {
            throw Error.invalidLocalFrame
        }
        guard completedTicks < UInt64.max else { throw Error.tickCounterExhausted }
        guard activeCells.count <= maximumCellsPerTick else { throw Error.tooManyCells }
        var seenCells = Set<UInt64>()
        for cell in activeCells {
            guard seenCells.insert(cell).inserted else { throw Error.duplicateCell }
        }
        var candidateCount = 0
        for cell in activeCells {
            let next = registry.candidateCount(in: EntityCellID(rawValue: cell))
            guard next <= maximumCandidatesPerTick - candidateCount else { throw Error.tooManyCandidates }
            candidateCount += next
        }
        var entities: [ActiveEntity] = []
        entities.reserveCapacity(candidateCount)
        for cell in activeCells {
            let result = registry.activeEntities(in: EntityCellID(rawValue: cell))
            for item in result.activeEntities {
                guard let local = item.transform.localPosition(relativeTo: origin,
                                  maximumAxisOffsetMeters: maximumAxisOffsetMeters) else {
                    throw Error.positionOutsideLocalFrame
                }
                entities.append(ActiveEntity(entity: SimulationEntity(handle: item.entity),
                    state: State(pose: item.transform, cell: cell, activation: .active), localPosition: local))
            }
        }
        guard detailAttemptCounter < UInt64.max else { throw Error.tickCounterExhausted }
        detailAttemptCounter += 1
        let tick = Tick(index: completedTicks, seconds: seconds, candidatesExamined: candidateCount,
                        activeEntities: entities, ownerID: queryOwnerID, detailAttemptID: detailAttemptCounter)
        stepping = true
        currentDetailAttempt = tick.detailAttemptID
        defer { stepping = false; currentDetailAttempt = nil }
        let mutations = try update(tick)
        guard mutations.count <= maximumMutationsPerTick else { throw Error.tooManyMutations }
        var seenEntities = Set<SimulationEntity>()
        for mutation in mutations {
            guard registry.contains(mutation.entity.handle) else { throw Error.invalidEntity }
            guard seenEntities.insert(mutation.entity).inserted else { throw Error.duplicateMutation }
        }
        for mutation in mutations {
            switch mutation {
            case let .set(entity, state): set(state, for: entity.handle)
            case let .destroy(entity): _ = registry.destroy(entity.handle)
            }
        }
        let results: [DeferredResult] = registry.applyDeferredMutations().map {
            switch $0 { case .destroyed: .destroyed; case .staleTarget: .staleTarget }
        }
        completedTicks += 1
        lastAcceptedDetailAttempt = tick.detailAttemptID
        return TickResult(tick: tick, deferredResults: results)
    }

    // Detail receipts are tied to the actual accepted attempt, not simply
    // the tick index (which is reused after a rejected mutation batch).
    package func detailTickIsOpen(_ tick: Tick) -> Bool {
        stepping && tick.ownerID == queryOwnerID && tick.detailAttemptID == currentDetailAttempt
    }

    package func detailTickWasAccepted(_ tick: Tick) -> Bool {
        !stepping && tick.ownerID == queryOwnerID && tick.detailAttemptID == lastAcceptedDetailAttempt
            && completedTicks > 0 && tick.index == completedTicks - 1
    }

    private func set(_ state: State, for handle: EntityHandle) {
        _ = registry.setTransform(state.pose, for: handle)
        _ = registry.setCellMembership(EntityCellID(rawValue: state.cell), for: handle)
        _ = registry.setActivation(state.activation == .active ? .active : .dormant, for: handle)
    }
}

extension EntitySimulation {
    /// Owner-serialized, consumer-owned component column. One entry per occupied
    /// slot at most, including stale entries. Destroy invalidates reads immediately.
    /// Storage is reclaimed on overwrite, explicit removal before destroy, or
    /// column teardown. Use lightweight values, not lifetime-sensitive resources.
    public final class Components<Value> {
        fileprivate weak var owner: EntitySimulation?
        fileprivate var entries: [Int: (entity: SimulationEntity, value: Value)] = [:]

        public init(in simulation: EntitySimulation) {
            owner = simulation
        }

        /// Pass nil to remove. Apply edits between ticks so a rejected mutation
        /// batch cannot leave partial component writes from the update callback.
        public func set(_ value: Value?, for entity: SimulationEntity) throws {
            guard let owner, owner.registry.contains(entity.handle) else { throw Error.invalidEntity }
            guard !owner.stepping else { throw Error.reentrantCall }
            entries[entity.handle.slot] = value.map { (entity, $0) }
        }

        /// Join against tick.activeEntities in its existing stable order.
        /// A tick retains its pose snapshot, while this lookup reads live data.
        public subscript(entity: SimulationEntity) -> Value? {
            guard owner?.registry.contains(entity.handle) == true,
                  let entry = entries[entity.handle.slot], entry.entity == entity else { return nil }
            return entry.value
        }
    }
}

extension EntitySimulation {
    /// A bounded index of one tick's active snapshot. Build once and reuse for
    /// several component joins. Component values are read at query time.
    public struct QueryIndex {
        fileprivate let ownerID: UUID
        fileprivate let active: [ActiveEntity]
        fileprivate let ordinals: [SimulationEntity: Int]

        fileprivate init(_ tick: Tick) {
            ownerID = tick.ownerID
            active = tick.activeEntities
            var positions: [SimulationEntity: Int] = [:]
            positions.reserveCapacity(active.count)
            for (position, item) in active.enumerated() { positions[item.entity] = position }
            ordinals = positions
        }
    }

    public struct QueryMatch<First, Second> {
        public let active: ActiveEntity
        public let first: First
        public let second: Second
    }

    /// Only ticks from this store may be indexed. Index construction costs
    /// O(active) memory and work and preserves the original tick order.
    public func queryIndex(for tick: Tick) throws -> QueryIndex {
        guard tick.ownerID == queryOwnerID else { throw Error.invalidQueryOwner }
        return QueryIndex(tick)
    }

    /// Intersects two columns with the selected tick. Work visits no more than
    /// the smallest of the active count and the two column entry counts, followed
    /// by sorting the matches back into tick order. Destroyed or recycled handles
    /// are rejected even if the index or a column retains an old entry.
    public func query<First, Second>(_ first: Components<First>, _ second: Components<Second>,
                                     in index: QueryIndex) throws -> [QueryMatch<First, Second>] {
        guard index.ownerID == queryOwnerID, first.owner === self, second.owner === self else {
            throw Error.invalidQueryOwner
        }
        if index.active.count <= first.entries.count && index.active.count <= second.entries.count {
            return index.active.compactMap { item in
                guard let a = first[item.entity], let b = second[item.entity] else { return nil }
                return QueryMatch(active: item, first: a, second: b)
            }
        }
        var matches: [(Int, QueryMatch<First, Second>)] = []
        func append(_ entity: SimulationEntity) {
            guard let ordinal = index.ordinals[entity], let a = first[entity], let b = second[entity] else { return }
            matches.append((ordinal, QueryMatch(active: index.active[ordinal], first: a, second: b)))
        }
        if first.entries.count <= second.entries.count {
            for entry in first.entries.values { append(entry.entity) }
        } else {
            for entry in second.entries.values { append(entry.entity) }
        }
        matches.sort { $0.0 < $1.0 }
        return matches.map { $0.1 }
    }
}

extension EntitySimulation {
    /// Maps game-owned IDs to live handles within one store. The game owns ID
    /// serialization and global uniqueness across stores. Calls are serialized
    /// with the store. A destroyed handle immediately stops resolving.
    /// There is at most one retained binding per registry slot, including stale
    /// bindings. IDs should have bounded storage and inexpensive hashing.
    public final class PersistentIdentities<ID: Hashable> {
        private weak var owner: EntitySimulation?
        private var byID: [ID: SimulationEntity] = [:]
        private var bySlot: [Int: ID] = [:]

        public enum BindingError: Swift.Error, Equatable { case idAlreadyBound }

        public init(in simulation: EntitySimulation) { owner = simulation }

        /// A live ID may not be assigned to a second entity. Rebinding one
        /// entity replaces its old ID. Stale bindings are reclaimed on reuse.
        public func bind(_ id: ID, to entity: SimulationEntity) throws {
            guard let owner, owner.registry.contains(entity.handle) else { throw Error.invalidEntity }
            guard !owner.stepping else { throw Error.reentrantCall }
            if let existing = byID[id], existing != entity, owner.registry.contains(existing.handle) {
                throw BindingError.idAlreadyBound
            }
            if let stale = byID[id], stale != entity {
                bySlot.removeValue(forKey: stale.handle.slot)
            }
            if let previous = bySlot[entity.handle.slot], previous != id {
                byID.removeValue(forKey: previous)
            }
            byID[id] = entity
            bySlot[entity.handle.slot] = id
        }

        public func unbind(_ id: ID) throws {
            guard let owner else { throw Error.invalidEntity }
            guard !owner.stepping else { throw Error.reentrantCall }
            if let entity = byID.removeValue(forKey: id) {
                bySlot.removeValue(forKey: entity.handle.slot)
            }
        }

        public func entity(for id: ID) -> SimulationEntity? {
            guard let entity = byID[id], owner?.registry.contains(entity.handle) == true else { return nil }
            return entity
        }

        public func id(for entity: SimulationEntity) -> ID? {
            guard owner?.registry.contains(entity.handle) == true,
                  let id = bySlot[entity.handle.slot], byID[id] == entity else { return nil }
            return id
        }
    }
}

extension EntitySimulation.QueryMatch: Sendable where First: Sendable, Second: Sendable {}

extension EntitySimulation {
    /// Run a pure read-only operation on a joined snapshot outside the tick.
    /// The owner applies results after checking that the entities are still live.
    /// Choose one partition for serial execution. Parallel admission errors are
    /// propagated without publishing partial results or silently bypassing budgets.
    /// Include captures, scratch and output storage in the per-job estimate.
    /// Invoke from the owner, never a worker waiting on its own scheduler.
    public static func mapSnapshot<A: Sendable, B: Sendable, Output: Sendable>(
        _ rows: [QueryMatch<A, B>], on jobs: EngineJobSystem,
        partitions: Int, estimatedBytesPerJob: Int,
        transform: @escaping @Sendable (QueryMatch<A, B>) throws -> Output
    ) async throws -> [Output] {
        guard rows.count <= maximumStoreCapacity, estimatedBytesPerJob > 0,
              (1...EngineJobSystemConfiguration.maximumWorkerCountLimit).contains(partitions)
        else { throw Error.invalidConfiguration }
        try Task.checkCancellation()
        if rows.isEmpty { return [] }
        let count = min(rows.count, partitions)
        let apply: @Sendable (ArraySlice<QueryMatch<A, B>>) throws -> [Output] = { slice in
            let output = try slice.map {
                try Task.checkCancellation()
                return try transform($0)
            }
            try Task.checkCancellation()
            return output
        }
        var handles: [EngineJobHandle<[Output]>] = []
        do {
            for part in 0..<count {
                try Task.checkCancellation()
                let slice = rows[(part * rows.count / count)..<((part + 1) * rows.count / count)]
                handles.append(try jobs.submit(estimatedMemoryBytes: estimatedBytesPerJob) {
                    try apply(slice)
                })
            }
            let submitted = handles
            return try await withTaskCancellationHandler {
                var output: [Output] = []
                output.reserveCapacity(rows.count)
                for handle in submitted { output.append(contentsOf: try await handle.value()) }
                try Task.checkCancellation()
                return output
            } onCancel: {
                for handle in submitted { handle.cancel() }
            }
        } catch {
            for handle in handles { handle.cancel() }
            throw error
        }
    }
}
