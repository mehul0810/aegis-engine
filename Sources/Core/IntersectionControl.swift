import Foundation

/// Single-owner, fixed-tick right of way for one authored junction. A bit shared
/// by two movements means they cannot occupy the junction simultaneously.
public struct IntersectionControl: Sendable {
    public struct Movement: Sendable {
        public enum Kind: Sendable { case lane, crossing }
        public let id: UInt64
        public let kind: Kind
        public let zones: UInt64
        public let priority: UInt8

        public init(id: UInt64, kind: Kind, zones: UInt64, priority: UInt8 = 0) {
            self.id = id
            self.kind = kind
            self.zones = zones
            self.priority = priority
        }
    }

    public struct Request: Equatable, Sendable {
        public let agent: UInt64
        public let movement: UInt64

        public init(agent: UInt64, movement: UInt64) {
            self.agent = agent
            self.movement = movement
        }
    }

    /// Return the original permit only after all its zones are physically clear.
    public struct Permit: Equatable, Sendable {
        public let agent: UInt64
        public let movement: UInt64
        public let tick: UInt64
        fileprivate let owner: UUID
    }

    public struct Result: Sendable {
        public let admitted: [Permit]
        public let active: [Permit]
        public let waiting: [UInt64]
        public let overdue: [UInt64]
    }

    public enum Failure: Error, Equatable {
        case invalidConfiguration, invalidTick, invalidSignal, invalidRequest, invalidRelease, capacity
    }

    private struct Entry: Sendable {
        let agent: UInt64
        let movement: Movement
        let since: UInt64
    }

    private let owner = UUID()
    private let capacity: Int
    private let maximumWaitTicks: UInt64
    private let movements: [UInt64: Movement]
    private let allZones: UInt64
    private var lastTick: UInt64?
    private var queue: [Entry] = []
    private var active: [Permit] = []

    public init(movements: [Movement], capacity: Int, maximumWaitTicks: UInt64) throws {
        guard (1...64).contains(movements.count), (1...256).contains(capacity), maximumWaitTicks > 0,
              movements.allSatisfy({ $0.zones != 0 }), Set(movements.map(\.id)).count == movements.count
        else { throw Failure.invalidConfiguration }
        self.movements = Dictionary(uniqueKeysWithValues: movements.map { ($0.id, $0) })
        allZones = movements.reduce(0) { $0 | $1.zones }
        self.capacity = capacity
        self.maximumWaitTicks = maximumWaitTicks
    }

    /// The caller owns signals and exit availability. Red lights and obstructions
    /// stop admissions. They never revoke a permit. A rejected batch consumes no tick.
    public mutating func advance(tick: UInt64, green: [UInt64], obstructedZones: UInt64 = 0,
                                 arrivals: [Request] = [], cleared: [Permit] = [],
                                 cancelled: [UInt64] = []) throws -> Result {
        if let lastTick, tick <= lastTick { throw Failure.invalidTick }
        guard green.count <= movements.count, obstructedZones & ~allZones == 0,
              green.allSatisfy({ movements[$0] != nil }), Set(green).count == green.count
        else { throw Failure.invalidSignal }
        guard cleared.count <= active.count, cancelled.count <= queue.count,
              Set(cleared.map(\.agent)).count == cleared.count, cleared.allSatisfy(active.contains),
              Set(cancelled).count == cancelled.count, Set(cancelled).isSubset(of: queue.map(\.agent))
        else { throw Failure.invalidRelease }
        guard arrivals.count <= capacity - active.count - queue.count + cleared.count + cancelled.count
        else { throw Failure.capacity }

        var registered = Set(queue.map(\.agent)).union(active.map(\.agent))
        var incoming: [Entry] = []
        for request in arrivals {
            guard let movement = movements[request.movement], registered.insert(request.agent).inserted
            else { throw Failure.invalidRequest }
            incoming.append(Entry(agent: request.agent, movement: movement, since: tick))
        }
        incoming.sort {
            if $0.movement.priority != $1.movement.priority { return $0.movement.priority > $1.movement.priority }
            return $0.agent < $1.agent
        }

        let removed = Set(cancelled)
        let released = Set(cleared.map(\.agent))
        active.removeAll { released.contains($0.agent) }
        let enabled = Set(green)
        var unavailable = active.reduce(obstructedZones) { $0 | movements[$1.movement]!.zones }
        var waiting: [Entry] = []
        var admitted: [Permit] = []
        for entry in queue + incoming where !removed.contains(entry.agent) {
            let movement = entry.movement
            guard enabled.contains(movement.id), movement.zones & obstructedZones == 0 else {
                waiting.append(entry)
                continue
            }
            if movement.zones & unavailable == 0 {
                admitted.append(Permit(agent: entry.agent, movement: movement.id, tick: tick, owner: owner))
            } else {
                waiting.append(entry)
            }
            // Protect the entire path of an older eligible waiter while prior
            // occupants drain, even when only one of its zones is occupied.
            unavailable |= movement.zones
        }
        active += admitted
        queue = waiting
        lastTick = tick
        return Result(admitted: admitted, active: active, waiting: waiting.map(\.agent),
                      overdue: waiting.filter { tick - $0.since >= maximumWaitTicks }.map(\.agent))
    }
}
