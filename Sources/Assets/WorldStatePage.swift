import AegisCore
import Foundation

/// A bounded, caller-owned group of changed entities. Use an exclusive
/// checkpoint directory per standalone page or WorldStateGroup. The consumer owns ID allocation and the meaning of each scalar.
public struct WorldStatePage: Equatable, Sendable {
    public enum Failure: Error, Equatable { case capacity, invalid, wrongRegion }

    public struct Delta: Equatable, Sendable {
        public let cell: UInt64
        public let value: Int64

        public init(cell: UInt64, value: Int64) {
            self.cell = cell
            self.value = value
        }
    }

    public struct Event: Equatable, Sendable {
        public let id: UInt64
        public let tick: UInt64
        public let entity: UInt64
        public let value: Int64
    }

    public static let maximumDeltas = 1_024
    public static let maximumPending = 512
    public static let maximumBatch = 64
    /// Fourteen full observation sets fit alongside all deltas and events
    /// in one checkpoint generation. Games choose how to group regions.
    public static let maximumObservers = 14
    public let region: UInt64
    /// Current tick. Events due at this tick can remain during partial advancement.
    public private(set) var tick: UInt64
    public private(set) var deltas: [UInt64: Delta] = [:]
    public private(set) var pending: [Event] = []
    public private(set) var lastIssuedID: UInt64 = 0
    public private(set) var knowledge: [UInt64: NPCDecision.Knowledge] = [:]

    /// A game-defined goal and its durable progress. Keep this token to reject
    /// late callbacks from a previous step, actor or activity.
    public struct Activity: Equatable, Sendable {
        public let region: UInt64
        public let actor: UInt64
        public let id: UInt64
        public let goal: UInt64
        public let target: UInt64
        public let step: UInt64
        /// Non-nil for activities with protected lifecycle tokens. The
        /// existing V5 field also advances on decision suspension/resumption.
        public let transferGeneration: UInt64?
    }

    /// Create one owner for each live timeline, replacing it on restore or rollback.
    /// Dispatch through the current owner, never an owner retained by a worker.
    /// Tokens are process-local and do not retain the page or its checkpoint.
    public final class ActivityTimeline: Sendable {
        public struct Callback: Sendable {
            fileprivate let owner: ActivityTimeline
            fileprivate let activity: Activity
        }

        public init() {}

        /// Only protected activities invalidate callbacks across a lifecycle round trip.
        public func capture(for actor: UInt64, in page: WorldStatePage) throws -> Callback {
            guard let activity = page.actorStates[actor]?.activity, activity.transferGeneration != nil
            else { throw Failure.invalid }
            return Callback(owner: self, activity: activity)
        }

        /// Capture sensor-driven work only for an actor in the current active
        /// decision set. Keep capture(for:in:) for game-managed work that is
        /// intentionally independent of decision membership.
        public func captureActive(for actor: UInt64, in page: WorldStatePage,
                                  observationSpace: UInt64, decisions: [UInt64: NPCDecision]) throws -> Callback {
            guard NPCDecisionBatch.accepts(decisions), let mind = decisions[actor],
                  let current = mind.knowledge(in: observationSpace), current.tick == page.tick,
                  page.pending.first?.tick != page.tick else { throw Failure.invalid }
            if let saved = page.knowledge[actor] {
                // A matching completed-tick snapshot must agree exactly. An
                // earlier snapshot can remain while an active mind advances.
                guard saved.space == observationSpace, saved.tick <= current.tick,
                      saved.tick != current.tick || saved == current else { throw Failure.invalid }
            }
            return try capture(for: actor, in: page)
        }

        public func advance(_ callback: Callback, in page: inout WorldStatePage) throws -> Callback {
            guard callback.owner === self else { throw Failure.invalid }
            return Callback(owner: self, activity: try page.advanceActivity(callback.activity))
        }

        /// The game chooses a replacement when its target disappears. Cancel
        /// without a relationship effect and publish the new task atomically.
        public func replan(_ callback: Callback, in page: inout WorldStatePage,
                           id: UInt64, goal: UInt64, target: UInt64) throws -> Callback {
            var staged = page
            try finish(callback, in: &staged)
            let next = try staged.beginTransferProtectedActivity(for: callback.activity.actor,
                                                                 id: id, goal: goal, target: target)
            page = staged
            return Callback(owner: self, activity: next)
        }

        public func finish(_ callback: Callback, in page: inout WorldStatePage,
                           relationship: Int64? = nil) throws {
            guard callback.owner === self else { throw Failure.invalid }
            try page.finishActivity(callback.activity, relationship: relationship)
        }

        /// Commit a confirmed activity, its directed relationship change and
        /// bounded future world events together. Resolve the target and verify
        /// actual facts with the game before calling. No external side effects
        /// are implied; the page's existing event protocol owns delivery.
        public func finish(_ callback: Callback, in page: inout WorldStatePage,
                           relationship: Int64? = nil, consequences: [ActivityConsequence]) throws {
            guard consequences.count <= WorldStatePage.maximumBatch,
                  page.pending.first?.tick != page.tick else { throw Failure.invalid }
            var staged = page
            try finish(callback, in: &staged, relationship: relationship)
            for effect in consequences {
                try staged.enqueue(id: effect.id, tick: effect.tick, entity: effect.entity, value: effect.value)
            }
            page = staged
        }
    }

    /// An opaque consumer-defined future event committed with an activity.
    /// IDs use the page's existing strictly increasing event namespace.
    public struct ActivityConsequence: Equatable, Sendable {
        public let id, tick, entity: UInt64
        public let value: Int64

        public init(id: UInt64, tick: UInt64, entity: UInt64, value: Int64) {
            self.id = id
            self.tick = tick
            self.entity = entity
            self.value = value
        }
    }

    public struct ActorState: Equatable, Sendable {
        public fileprivate(set) var lastActivityID: UInt64
        public fileprivate(set) var activity: Activity?
        public fileprivate(set) var relationships: [UInt64: Int64] = [:]
    }

    public static let maximumActorStates = 14
    public static let maximumRelationshipsPerActor = 7
    public private(set) var actorStates: [UInt64: ActorState] = [:]
    // Once selected, the page retains V5 even after the protected task ends.
    // This avoids a capacity increase when publishing a completed group.
    private var protectedEncoding = false

    /// IDs increase per actor. A target may be dormant or outside this page.
    /// Resolve its identity and availability in the game before acting.
    @discardableResult
    public mutating func beginActivity(for actor: UInt64, id: UInt64, goal: UInt64,
                                       target: UInt64) throws -> Activity {
        try beginActivity(for: actor, id: id, goal: goal, target: target, protected: false)
    }

    /// Opts this activity into version 5 persistence and invalidates its token
    /// on each transfer and decision lifecycle transition. Older readers cannot
    /// load a page containing it.
    @discardableResult
    public mutating func beginTransferProtectedActivity(for actor: UInt64, id: UInt64, goal: UInt64,
                                                        target: UInt64) throws -> Activity {
        try beginActivity(for: actor, id: id, goal: goal, target: target, protected: true)
    }

    private mutating func beginActivity(for actor: UInt64, id: UInt64, goal: UInt64,
                                        target: UInt64, protected: Bool) throws -> Activity {
        let old = actorStates[actor]
        guard deltas[actor] != nil, goal != 0, old?.activity == nil,
              id > (old?.lastActivityID ?? 0) else { throw Failure.invalid }
        guard old != nil || actorStates.count < Self.maximumActorStates else { throw Failure.capacity }
        let task = Activity(region: region, actor: actor, id: id, goal: goal, target: target, step: 0,
                            transferGeneration: protected ? 0 : nil)
        if protected { protectedEncoding = true }
        actorStates[actor] = ActorState(lastActivityID: id, activity: task,
                                       relationships: old?.relationships ?? [:])
        return task
    }

    @discardableResult
    public mutating func advanceActivity(_ expected: Activity) throws -> Activity {
        guard actorStates[expected.actor]?.activity == expected, expected.step < UInt64.max
        else { throw Failure.invalid }
        let next = Activity(region: region, actor: expected.actor, id: expected.id, goal: expected.goal,
                            target: expected.target, step: expected.step + 1,
                            transferGeneration: expected.transferGeneration)
        actorStates[expected.actor]?.activity = next
        return next
    }

    /// End once, optionally replacing the directed relationship to this
    /// target with a game-computed value. Cancellation leaves it unchanged.
    public mutating func finishActivity(_ expected: Activity, relationship: Int64? = nil) throws {
        guard var state = actorStates[expected.actor], state.activity == expected else { throw Failure.invalid }
        if let relationship {
            guard state.relationships[expected.target] != nil ||
                  state.relationships.count < Self.maximumRelationshipsPerActor else { throw Failure.capacity }
            state.relationships[expected.target] = relationship
        }
        state.activity = nil
        actorStates[expected.actor] = state
    }

    /// The game selects eviction explicitly. Never silently drop a relationship.
    public mutating func forgetRelationship(for actor: UInt64, target: UInt64) throws {
        guard actorStates[actor]?.relationships[target] != nil else { throw Failure.invalid }
        actorStates[actor]?.relationships[target] = nil
    }

    public init(region: UInt64, tick: UInt64) {
        self.region = region
        self.tick = tick
    }

    public mutating func set(entity: UInt64, cell: UInt64, value: Int64) throws {
        guard deltas.count < Self.maximumDeltas || deltas[entity] != nil else { throw Failure.capacity }
        deltas[entity] = Delta(cell: cell, value: value)
    }

    /// Publish a current observation set with this entity's state. Dormant
    /// advancement preserves the timestamp. Clear before reusing an identity.
    public mutating func setKnowledge(_ value: NPCDecision.Knowledge?, for entity: UInt64) throws {
        guard deltas[entity] != nil else { throw Failure.invalid }
        if let value {
            guard value.tick == tick else { throw Failure.invalid }
            guard knowledge.count < Self.maximumObservers || knowledge[entity] != nil else { throw Failure.capacity }
        }
        knowledge[entity] = value
    }

    /// Keep progress and relationships intact while invalidating asynchronous
    /// work captured before a protected actor changes its decision membership.
    /// The V5 generation is already durable; no new save layout is needed.
    private mutating func invalidateActivityCallbacks(for actor: UInt64) throws {
        guard let task = actorStates[actor]?.activity, let generation = task.transferGeneration else { return }
        guard generation < UInt64.max else { throw Failure.capacity }
        actorStates[actor]?.activity = Activity(region: task.region, actor: task.actor, id: task.id,
            goal: task.goal, target: task.target, step: task.step, transferGeneration: generation + 1)
    }

    /// Game-owned sensing settings for a previously suspended identity.
    public struct DecisionResume: Sendable {
        public let id: UInt64
        public let sightRadius: Int
        public let cosHalfFOV: Double

        public init(id: UInt64, sightRadius: Int, cosHalfFOV: Double) {
            self.id = id
            self.sightRadius = sightRadius
            self.cosHalfFOV = cosHalfFOV
        }
    }

    /// Exchange a page's active minds at a completed tick. Keep actor state,
    /// scheduled events and physical ownership independent of sensing detail.
    /// The page retains the last observation snapshot until explicitly refreshed.
    /// Protected activities revoke old decision-work callbacks at both boundaries;
    /// capture fresh work only after revalidating the resumed target. Legacy
    /// activity semantics are unchanged. Capture active knowledge again before
    /// saving a later tick.
    public mutating func exchangeDecisions(at completedTick: UInt64, in space: UInt64,
        actors: inout [UInt64: NPCDecision], suspending: [UInt64], resuming: [DecisionResume]) throws {
        guard tick == completedTick, pending.first?.tick != tick else { throw Failure.invalid }
        guard NPCDecisionBatch.accepts(actors), suspending.count <= Self.maximumObservers,
              resuming.count <= Self.maximumObservers,
              actors.count - suspending.count + resuming.count <= NPCDecisionBatch.maximumActors else { throw Failure.capacity }

        var staged = self
        var active = actors
        var changed = Set<UInt64>()
        for id in suspending {
            guard changed.insert(id).inserted, let mind = active.removeValue(forKey: id),
                  let observed = mind.knowledge(in: space),
                  knowledge[id].map({ $0.space == space }) ?? true else { throw Failure.invalid }
            try staged.setKnowledge(observed, for: id)
            try staged.invalidateActivityCallbacks(for: id)
        }
        for request in resuming {
            let id = request.id
            guard changed.insert(id).inserted, active[id] == nil,
                  let saved = knowledge[id],
                  let mind = NPCDecision(resuming: saved, in: space, through: tick,
                    sightRadius: request.sightRadius, cosHalfFOV: request.cosHalfFOV)
            else { throw Failure.invalid }
            try staged.invalidateActivityCallbacks(for: id)
            // Publish the pruned, current-tick snapshot as part of resumption.
            // Never persist expired observations from the old dormant record
            // after the restored active mind has discarded them.
            guard let current = mind.knowledge(in: space) else { throw Failure.invalid }
            try staged.setKnowledge(current, for: id)
            active[id] = mind
        }
        self = staged
        actors = active
    }

    /// Issue positive, strictly increasing IDs even when due ticks are out of order.
    public mutating func enqueue(id: UInt64, tick: UInt64, entity: UInt64, value: Int64) throws {
        guard id > lastIssuedID, tick > self.tick, deltas[entity] != nil else { throw Failure.invalid }
        guard pending.count < Self.maximumPending else { throw Failure.capacity }
        let index = pending.firstIndex { $0.tick > tick } ?? pending.count
        pending.insert(Event(id: id, tick: tick, entity: entity, value: value), at: index)
        lastIssuedID = id
    }

    /// Reduce due events in (tick, ID) order. The callback must be pure. A throw rolls
    /// back this entire batch. Keep the region dormant until this returns true.
    @discardableResult
    public mutating func advance(to target: UInt64, maximumEvents: Int,
                                 apply: (Event, Int64) throws -> Int64) throws -> Bool {
        try advanceEntities(to: target, maximumEvents: maximumEvents) { event, previous in
            Delta(cell: previous.cell, value: try apply(event, previous.value))
        }
    }

    /// Atomically update both cell and value inside this region. The game validates
    /// membership and interprets event values. Throw to reject an entire batch.
    /// A later event for the same entity observes the staged result.
    @discardableResult
    public mutating func advanceEntities(to target: UInt64, maximumEvents: Int,
                                         apply: (Event, Delta) throws -> Delta) throws -> Bool {
        guard target >= tick, (1...Self.maximumBatch).contains(maximumEvents) else { throw Failure.invalid }
        var staged: [UInt64: Delta] = [:]
        var count = 0
        for event in pending.prefix(maximumEvents) {
            guard event.tick <= target else { break }
            guard let old = staged[event.entity] ?? deltas[event.entity] else { throw Failure.invalid }
            staged[event.entity] = try apply(event, old)
            count += 1
        }
        for (entity, value) in staged {
            deltas[entity] = value
        }
        if count > 0 { tick = pending[count - 1].tick }
        pending.removeFirst(count)
        if let next = pending.first, next.tick <= target {
            return false
        }
        tick = target
        return true
    }

    /// Run on the serialized storage owner outside the simulation loop.
    public func save(to store: CheckpointStore, beforePublish: () throws -> Void = {}) throws {
        try store.save(encoded(), validate: { _ = try Self.decode($0, region: region) },
                       beforePublish: beforePublish)
    }

    public static func load(from store: CheckpointStore, region: UInt64) throws -> Self? {
        try store.load().map { try decode($0, region: region) }
    }

    private static let v1 = Data("AEGWLD01".utf8)
    private static let v2 = Data("AEGWLD02".utf8)
    private static let v3 = Data("AEGWLD03".utf8)

    private static let v4 = Data("AEGWLD04".utf8)
    private static let v5 = Data("AEGWLD05".utf8)

    func encoded() -> Data {
        let protected = protectedEncoding
        var bytes = protected ? Self.v5 : (actorStates.isEmpty ? (knowledge.isEmpty ? Self.v2 : Self.v3) : Self.v4)
        func write(_ word: UInt64) {
            withUnsafeBytes(of: word.bigEndian) { bytes.append(contentsOf: $0) }
        }
        if protected {
            write(region); write(tick); write(lastIssuedID)
            for count in [deltas.count, pending.count, knowledge.count, actorStates.count] {
                var value = UInt16(count).bigEndian
                withUnsafeBytes(of: &value) { bytes.append(contentsOf: $0) }
            }
        } else {
            write(region); write(tick); write(UInt64(deltas.count)); write(lastIssuedID); write(UInt64(pending.count))
            if !knowledge.isEmpty || !actorStates.isEmpty { write(UInt64(knowledge.count)) }
            if !actorStates.isEmpty { write(UInt64(actorStates.count)) }
        }
        for (id, delta) in deltas.sorted(by: { $0.key < $1.key }) {
            write(id)
            write(delta.cell)
            write(UInt64(bitPattern: delta.value))
        }
        for event in pending {
            write(event.id)
            write(event.tick)
            write(event.entity)
            write(UInt64(bitPattern: event.value))
        }
        for (entity, state) in knowledge.sorted(by: { $0.key < $1.key }) {
            write(entity)
            write(state.space)
            write(state.tick)
            write(UInt64(state.capacity))
            write(state.memoryTicks)
            write(UInt64(state.observations.count))
            for item in state.observations {
                write(item.id)
                write(UInt64(bitPattern: Int64(item.cell.x)))
                write(UInt64(bitPattern: Int64(item.cell.y)))
                write(item.sense == .sight ? 0 : 1)
                write(item.observedAt)
                write(item.strength.bitPattern)
            }
        }
        for (actor, state) in actorStates.sorted(by: { $0.key < $1.key }) {
            write(actor)
            write(state.lastActivityID)
            write(state.activity?.goal ?? 0)
            write(state.activity?.target ?? 0)
            write(state.activity?.step ?? 0)
            if protected {
                write(state.activity?.transferGeneration ?? 0)
                bytes.append(UInt8(state.relationships.count) | (state.activity?.transferGeneration == nil ? 0 : 0x80))
            } else {
                write(UInt64(state.relationships.count))
            }
            for (target, value) in state.relationships.sorted(by: { $0.key < $1.key }) {
                write(target)
                write(UInt64(bitPattern: value))
            }
        }
        return bytes
    }

    static func decode(_ bytes: Data, region: UInt64) throws -> Self {
        let legacy = bytes.starts(with: v1)
        let protected = bytes.starts(with: v5)
        let hasActors = protected || bytes.starts(with: v4)
        let hasKnowledge = hasActors || bytes.starts(with: v3)
        let header = protected ? 40 : (hasActors ? 64 : (legacy ? 32 : (hasKnowledge ? 56 : 48)))
        guard (legacy || hasKnowledge || bytes.starts(with: v2)), bytes.count >= header else { throw Failure.invalid }
        var offset = bytes.startIndex + 8
        func read() -> UInt64 {
            defer { offset += 8 }
            return bytes[offset..<(offset + 8)].reduce(0) { ($0 << 8) | UInt64($1) }
        }
        guard read() == region else { throw Failure.wrongRegion }
        var page = Self(region: region, tick: read())
        page.protectedEncoding = protected
        let entities: UInt64, events: UInt64, observers: UInt64, actors: UInt64
        if protected {
            page.lastIssuedID = read()
            func readCount() -> UInt64 {
                defer { offset += 2 }
                return UInt64(bytes[offset]) << 8 | UInt64(bytes[offset + 1])
            }
            entities = readCount(); events = readCount(); observers = readCount(); actors = readCount()
        } else {
            entities = read()
            page.lastIssuedID = legacy ? 0 : read()
            events = legacy ? 0 : read()
            observers = hasKnowledge ? read() : 0
            actors = hasActors ? read() : 0
        }
        guard entities <= UInt64(maximumDeltas), events <= UInt64(maximumPending),
              observers <= UInt64(maximumObservers), !hasKnowledge || hasActors || observers > 0,
              (!hasActors || protected || actors > 0), actors <= UInt64(maximumActorStates),
              bytes.count >= header + Int(entities) * 24 + Int(events) * 32 else { throw Failure.invalid }
        var previous: UInt64?
        for _ in 0..<entities {
            let id = read()
            if let previous, id <= previous { throw Failure.invalid }
            previous = id
            try page.set(entity: id, cell: read(), value: Int64(bitPattern: read()))
        }
        var seen = Set<UInt64>()
        for _ in 0..<events {
            let event = Event(id: read(), tick: read(), entity: read(), value: Int64(bitPattern: read()))
            guard event.id > 0, event.id <= page.lastIssuedID, seen.insert(event.id).inserted,
                  event.tick >= page.tick, page.deltas[event.entity] != nil else { throw Failure.invalid }
            if let last = page.pending.last, (last.tick, last.id) >= (event.tick, event.id) {
                throw Failure.invalid
            }
            page.pending.append(event)
        }
        previous = nil
        for _ in 0..<observers {
            guard bytes.endIndex - offset >= 48 else { throw Failure.invalid }
            let entity = read(), space = read(), tick = read(), capacity = read(), age = read(), count = read()
            guard page.deltas[entity] != nil, previous.map({ $0 < entity }) ?? true, tick <= page.tick,
                  capacity <= 32, count <= capacity, bytes.endIndex - offset >= Int(count) * 48
            else { throw Failure.invalid }
            previous = entity
            var items = [NPCDecision.Memory]()
            for _ in 0..<count {
                let id = read(), x = Int64(bitPattern: read()), y = Int64(bitPattern: read()), sense = read()
                guard sense <= 1, let cx = Int(exactly: x), let cy = Int(exactly: y) else { throw Failure.invalid }
                items.append(.init(id: id, cell: [cx, cy], sense: sense == 0 ? .sight : .hearing,
                                   observedAt: read(), strength: Double(bitPattern: read())))
            }
            guard let state = NPCDecision.Knowledge(space: space, tick: tick, capacity: Int(capacity),
                                                    memoryTicks: age, observations: items) else { throw Failure.invalid }
            page.knowledge[entity] = state
        }
        previous = nil
        for _ in 0..<actors {
            guard bytes.endIndex - offset >= (protected ? 49 : 48) else { throw Failure.invalid }
            let actor = read(), id = read(), goal = read(), target = read(), step = read()
            let generation = protected ? read() : 0
            let flags: UInt8
            let count: UInt64
            if protected {
                flags = bytes[offset]; offset += 1
                count = UInt64(flags & 7)
            } else {
                flags = 0; count = read()
            }
            let isProtected = flags & 0x80 != 0
            guard page.deltas[actor] != nil, previous.map({ $0 < actor }) ?? true, id > 0,
                  goal != 0 || (target == 0 && step == 0),
                  flags & 0x78 == 0, (!isProtected || goal != 0),
                  (isProtected || generation == 0),
                  count <= UInt64(maximumRelationshipsPerActor), bytes.endIndex - offset >= Int(count) * 16
            else { throw Failure.invalid }
            previous = actor
            let task = goal == 0 ? nil : Activity(region: region, actor: actor, id: id, goal: goal, target: target,
                                                   step: step, transferGeneration: isProtected ? generation : nil)
            var state = ActorState(lastActivityID: id, activity: task)
            var priorTarget: UInt64?
            for _ in 0..<count {
                let key = read()
                guard priorTarget.map({ $0 < key }) ?? true else { throw Failure.invalid }
                priorTarget = key
                state.relationships[key] = Int64(bitPattern: read())
            }
            page.actorStates[actor] = state
        }
        guard offset == bytes.endIndex else { throw Failure.invalid }
        return page
    }
}

extension WorldStatePage {
    /// Called only on staged copies. Future events join the destination's
    /// queue after existing events at the same tick. Page IDs never migrate.
    mutating func move(_ entity: UInt64, to destination: inout Self, cell: UInt64,
                       space: UInt64) throws -> [UInt64: UInt64] {
        guard region != destination.region, tick == destination.tick,
              pending.first?.tick != tick, destination.pending.first?.tick != tick,
              let delta = deltas[entity], destination.deltas[entity] == nil else { throw Failure.invalid }
        try destination.set(entity: entity, cell: cell, value: delta.value)
        if let retained = knowledge[entity] {
            guard retained.space == space else { throw Failure.invalid }
            guard destination.knowledge.count < Self.maximumObservers else { throw Failure.capacity }
            destination.knowledge[entity] = retained
        }
        if var state = actorStates[entity] {
            guard destination.actorStates.count < Self.maximumActorStates else { throw Failure.capacity }
            if let task = state.activity {
                let generation: UInt64?
                if let previous = task.transferGeneration {
                    guard previous < UInt64.max else { throw Failure.capacity }
                    generation = previous + 1
                    destination.protectedEncoding = true
                } else {
                    generation = nil
                }
                state.activity = Activity(region: destination.region, actor: entity, id: task.id,
                                          goal: task.goal, target: task.target, step: task.step,
                                          transferGeneration: generation)
            }
            destination.actorStates[entity] = state
        }
        let moving = pending.filter { $0.entity == entity }
        guard moving.count <= Self.maximumPending - destination.pending.count,
              UInt64(moving.count) <= UInt64.max - destination.lastIssuedID else { throw Failure.capacity }
        var ids: [UInt64: UInt64] = [:]
        if !moving.isEmpty {
            var merged: [Event] = []
            var index = 0
            for event in moving {
                while index < destination.pending.count && destination.pending[index].tick <= event.tick {
                    merged.append(destination.pending[index])
                    index += 1
                }
                destination.lastIssuedID += 1
                ids[event.id] = destination.lastIssuedID
                merged.append(Event(id: destination.lastIssuedID, tick: event.tick, entity: entity, value: event.value))
            }
            merged.append(contentsOf: destination.pending[index...])
            destination.pending = merged
            pending.removeAll { $0.entity == entity }
        }
        deltas[entity] = nil
        knowledge[entity] = nil
        actorStates[entity] = nil
        return ids
    }
}
