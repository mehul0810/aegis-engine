/// Translates complete game-authored occupancy snapshots into ordered
/// GameplayComposition transitions. The caller owns trigger geometry,
/// collision queries, resident status and delivery of committed directives.
public struct GameplayTrigger: Sendable {
    public struct Definition: Sendable {
        public let id: UInt16
        public let machine: UInt16
        public let onEnter: UInt16
        public let onExit: UInt16
        public init(id: UInt16, machine: UInt16, onEnter: UInt16, onExit: UInt16) {
            self.id = id
            self.machine = machine
            self.onEnter = onEnter
            self.onExit = onExit
        }
    }

    public struct Observation: Sendable {
        public let trigger: UInt16
        public let occupied: Bool
        public init(trigger: UInt16, occupied: Bool) {
            self.trigger = trigger
            self.occupied = occupied
        }
    }
    public enum Failure: Error, Equatable {
        case invalidDefinition, incompleteSnapshot, invalidTick
    }
    public static let maximumTriggers = 64
    private let definitions: [Definition]
    private var occupied = Set<UInt16>()
    private var lastTick: UInt64?

    public init(definitions: [Definition]) throws {
        guard (1...Self.maximumTriggers).contains(definitions.count),
              definitions.allSatisfy({ $0.id > 0 && $0.machine > 0 && $0.onEnter > 0 && $0.onExit > 0 }),
              Set(definitions.map(\.id)).count == definitions.count else { throw Failure.invalidDefinition }
        self.definitions = definitions.sorted { $0.id < $1.id }
    }

    /// Supply one observation for every configured trigger. Missing (unloaded
    /// or unknown) volumes are not treated as exits. Each transition is from
    /// no occupants to at least one, or the reverse. Initial state is empty.
    /// Keep one owner per composition and serialize calls with its other use.
    /// A rejected observation or composition transition leaves both owners
    /// unchanged. Returned directives have been committed, not merely previewed.
    public mutating func advance(tick: UInt64, observations: [Observation],
                                 composition: inout GameplayCompositionV1,
                                 expectedRevision: UInt64) throws -> [GameplayCompositionV1.Directive] {
        guard lastTick.map({ tick > $0 }) ?? true else { throw Failure.invalidTick }
        guard observations.count == definitions.count else { throw Failure.incompleteSnapshot }
        guard !composition.isClosed else { throw GameplayCompositionV1.Failure.closed }
        guard composition.revision == expectedRevision else { throw GameplayCompositionV1.Failure.staleRevision }

        var next = Set<UInt16>()
        var seen = Set<UInt16>()
        for observation in observations {
            guard seen.insert(observation.trigger).inserted else { throw Failure.incompleteSnapshot }
            if observation.occupied { next.insert(observation.trigger) }
        }
        var inputs: [GameplayCompositionV1.Input] = []
        inputs.reserveCapacity(definitions.count)
        for definition in definitions {
            guard seen.contains(definition.id) else { throw Failure.incompleteSnapshot }
            let was = occupied.contains(definition.id), isNow = next.contains(definition.id)
            if was != isNow {
                inputs.append(.init(machine: definition.machine, value: isNow ? definition.onEnter : definition.onExit))
            }
        }
        let directives: [GameplayCompositionV1.Directive]
        if inputs.isEmpty { directives = [] }
        else { directives = try composition.advance(inputs, expectedRevision: expectedRevision) }
        occupied = next
        lastTick = tick
        return directives
    }
}
