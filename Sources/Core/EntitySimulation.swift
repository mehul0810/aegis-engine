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
        case tickCounterExhausted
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
    private let registry: EntityRegistry
    private var stepping = false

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
        let tick = Tick(index: completedTicks, seconds: seconds, candidatesExamined: candidateCount,
                        activeEntities: entities)
        stepping = true
        defer { stepping = false }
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
        return TickResult(tick: tick, deferredResults: results)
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
        private weak var owner: EntitySimulation?
        private var entries: [Int: (entity: SimulationEntity, value: Value)] = [:]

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
