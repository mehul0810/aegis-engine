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

    private static func precedes(_ lhs: Entry, _ rhs: Entry) -> Bool {
        if lhs.since != rhs.since { return lhs.since < rhs.since }
        if lhs.movement.priority != rhs.movement.priority { return lhs.movement.priority > rhs.movement.priority }
        return lhs.agent < rhs.agent
    }

    // Compare the complete authored table, including unused movements. Changing
    // the meaning of any zone requires a new game-owned junction identity.
    private func header(junctionID: UInt64, tick: UInt64, occupied: Int, waiting: Int) -> Data {
        var data = Data("AEGJCT01".utf8)
        for word in [junctionID, tick, UInt64(capacity), maximumWaitTicks,
                     UInt64(movements.count), UInt64(occupied), UInt64(waiting)] {
            withUnsafeBytes(of: word.bigEndian) { data.append(contentsOf: $0) }
        }
        for movement in movements.values.sorted(by: { $0.id < $1.id }) {
            let policy = UInt64(movement.priority) | (movement.kind == .crossing ? 256 : 0)
            Self.append(movement.id, movement.zones, policy, to: &data)
        }
        return data
    }

    private static func append(_ a: UInt64, _ b: UInt64, _ c: UInt64, to data: inout Data) {
        for word in [a, b, c] {
            withUnsafeBytes(of: word.bigEndian) { data.append(contentsOf: $0) }
        }
    }

    /// Save after a committed tick alongside the game's physical state and
    /// approach roster. A permit's transient owner never crosses a restart.
    public func checkpoint(junctionID: UInt64, tick: UInt64) throws -> Data {
        guard lastTick == tick else { throw Failure.invalidTick }
        var data = header(junctionID: junctionID, tick: tick, occupied: active.count, waiting: queue.count)
        for permit in active {
            Self.append(permit.agent, permit.movement, permit.tick, to: &data)
        }
        for entry in queue {
            Self.append(entry.agent, entry.movement.id, entry.since, to: &data)
        }
        return data
    }

    private func checkpointSize(occupied: Int, waiting: Int) throws -> Int {
        guard occupied <= min(capacity, 64), waiting <= capacity - occupied else { throw Failure.invalidRequest }
        return 64 + 24 * (movements.count + occupied + waiting)
    }

    /// Restore into an unused controller. Independently reconcile the occupied
    /// and waiting rosters from game state before resuming motion. Returned
    /// permits replace old clearance tokens and are not new admissions.
    public mutating func restoreCheckpoint(_ data: Data, junctionID: UInt64, tick: UInt64,
        occupied: [Request], waiting: [Request]) throws -> [Permit] {
        guard lastTick == nil else { throw Failure.invalidTick }
        guard data.count == (try checkpointSize(occupied: occupied.count, waiting: waiting.count)) else {
            throw Failure.invalidRequest
        }
        let expected = header(junctionID: junctionID, tick: tick, occupied: occupied.count, waiting: waiting.count)
        guard data.starts(with: expected) else { throw Failure.invalidConfiguration }
        var roster = [UInt64: UInt64]()
        for request in occupied + waiting {
            guard movements[request.movement] != nil,
                  roster.updateValue(request.movement, forKey: request.agent) == nil
            else { throw Failure.invalidRequest }
        }
        let occupants = Set(occupied.map(\.agent))
        var offset = data.startIndex + expected.count
        func read() -> UInt64 {
            defer { offset += 8 }
            return data[offset..<(offset + 8)].reduce(0) { ($0 << 8) | UInt64($1) }
        }
        var restored = try Self(movements: Array(movements.values), capacity: capacity,
                                maximumWaitTicks: maximumWaitTicks)
        var zones: UInt64 = 0
        for index in 0..<(occupied.count + waiting.count) {
            let agent = read()
            let id = read()
            let since = read()
            let inside = index < occupied.count
            guard since <= tick, occupants.contains(agent) == inside,
                  roster.removeValue(forKey: agent) == id, let movement = movements[id]
            else { throw Failure.invalidRequest }
            if inside {
                guard zones & movement.zones == 0, since >= (restored.active.last?.tick ?? 0)
                else { throw Failure.invalidRequest }
                zones |= movement.zones
                restored.active.append(Permit(agent: agent, movement: id, tick: since, owner: restored.owner))
            } else {
                let entry = Entry(agent: agent, movement: movement, since: since)
                if let prior = restored.queue.last, !Self.precedes(prior, entry) { throw Failure.invalidRequest }
                restored.queue.append(entry)
            }
        }
        restored.lastTick = tick
        self = restored
        return active
    }

    /// A local, outward-facing boundary beyond all conflicts for one movement.
    public struct ExitPlane: Sendable {
        public let movement: UInt64
        public let point: SIMD2<Double>
        public let outward: SIMD2<Double>
        public let margin: Double

        public init?(movement: UInt64, point: SIMD2<Double>, outward: SIMD2<Double>, margin: Double = 0) {
            guard point.x.isFinite, point.y.isFinite, margin.isFinite, margin >= 0,
                  let normal = Self.unit(outward) else { return nil }
            self.movement = movement
            self.point = point
            self.outward = normal
            self.margin = margin
        }

        fileprivate static func unit(_ vector: SIMD2<Double>) -> SIMD2<Double>? {
            guard vector.x.isFinite, vector.y.isFinite else { return nil }
            let scale = max(abs(vector.x), abs(vector.y))
            guard scale > 0 else { return nil }
            let v = vector / scale
            return v / hypot(v.x, v.y)
        }
    }

    /// Supply a conservative oriented rectangle in the same local frame as the exit.
    public struct ExitSample: Sendable {
        fileprivate let permit: Permit
        fileprivate let clear: Bool

        public init(permit: Permit, exit: ExitPlane, center: SIMD2<Double>, forward: SIMD2<Double>,
                    halfLength: Double, halfWidth: Double) throws {
            let delta = center - exit.point
            let scale = abs(delta.x) + abs(delta.y) + halfLength + halfWidth + exit.margin
            guard permit.movement == exit.movement, halfLength > 0, halfWidth > 0, scale.isFinite,
                  let heading = ExitPlane.unit(forward) else { throw Failure.invalidRelease }
            let n = exit.outward
            let distance = delta.x * n.x + delta.y * n.y
            let extent = halfLength * abs(heading.x * n.x + heading.y * n.y)
                       + halfWidth * abs(heading.x * n.y - heading.y * n.x)
            // Keep tangent rectangles and numerically ambiguous contacts occupied.
            let tolerance = max(Double.leastNormalMagnitude, scale * (32 * Double.ulpOfOne))
            self.permit = permit
            self.clear = distance > extent + exit.margin + tolerance
        }
    }

    /// Omitted and uncleared bodies retain their permits. Sample at the current tick.
    public mutating func advance(tick: UInt64, green: [UInt64], obstructedZones: UInt64 = 0,
                                 arrivals: [Request] = [], checking exits: [ExitSample],
                                 cancelled: [UInt64] = []) throws -> Result {
        guard exits.count <= active.count, Set(exits.map { $0.permit.agent }).count == exits.count,
              exits.allSatisfy({ active.contains($0.permit) }) else { throw Failure.invalidRelease }
        return try advance(tick: tick, green: green, obstructedZones: obstructedZones, arrivals: arrivals,
                           cleared: exits.compactMap { $0.clear ? $0.permit : nil }, cancelled: cancelled)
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
        incoming.sort(by: Self.precedes)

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
        return report(tick: tick, admitted: admitted)
    }

    private func report(tick: UInt64, admitted: [Permit]) -> Result {
        Result(admitted: admitted, active: active, waiting: queue.map(\.agent),
               overdue: queue.filter { tick - $0.since >= maximumWaitTicks }.map(\.agent))
    }
}

extension IntersectionControl {
    /// Two junctions connected by a one-vehicle lane. Use fresh, distinct gates
    /// and advance them exclusively through this owner. The receiving lane is
    /// private to the link. Its queue always has one slot reserved for transfer.
    public struct Link: Sendable {
        public struct Input: Sendable {
            let green: [UInt64]
            let obstructedZones: UInt64
            let arrivals: [Request]
            let exits: [ExitSample]
            let cancelled: [UInt64]

            public init(green: [UInt64], obstructedZones: UInt64 = 0, arrivals: [Request] = [],
                        checking exits: [ExitSample] = [], cancelled: [UInt64] = []) {
                self.green = green
                self.obstructedZones = obstructedZones
                self.arrivals = arrivals
                self.exits = exits
                self.cancelled = cancelled
            }
        }

        public struct Report: Sendable {
            public let upstream: Result
            public let downstream: Result
            public let reservedBy: UInt64?
            public let transferred: UInt64?
        }

        private var upstream: IntersectionControl
        private var downstream: IntersectionControl
        private let departure: UInt64
        private let receiving: UInt64

        public init(upstream: IntersectionControl, departure: UInt64,
                    downstream: IntersectionControl, receiving: UInt64) throws {
            guard upstream.owner != downstream.owner, upstream.lastTick == nil, downstream.lastTick == nil,
                  upstream.movements[departure]?.kind == .lane, downstream.movements[receiving]?.kind == .lane
            else { throw Failure.invalidConfiguration }
            // A game may reuse the same templates for another independent link.
            func fresh(_ gate: IntersectionControl) throws -> IntersectionControl {
                try IntersectionControl(movements: Array(gate.movements.values), capacity: gate.capacity,
                                        maximumWaitTicks: gate.maximumWaitTicks)
            }
            self.upstream = try fresh(upstream)
            self.departure = departure
            self.downstream = try fresh(downstream)
            self.receiving = receiving
        }

        /// Independently reconstructed membership from the same world generation.
        public struct Roster: Sendable {
            let occupied: [Request]
            let waiting: [Request]

            public init(occupied: [Request] = [], waiting: [Request] = []) {
                self.occupied = occupied
                self.waiting = waiting
            }
        }

        private func header(linkID: UInt64) -> Data {
            var data = Data("AEGLNK01".utf8)
            IntersectionControl.append(linkID, departure, receiving, to: &data)
            return data
        }

        /// The link ID identifies the ordered pair and its storage geometry.
        public func checkpoint(linkID: UInt64, tick: UInt64) throws -> Data {
            var data = header(linkID: linkID)
            data.append(try upstream.checkpoint(junctionID: 0, tick: tick))
            data.append(try downstream.checkpoint(junctionID: 1, tick: tick))
            return data
        }

        /// Restore both gates together. No admissions or transfers are replayed.
        public mutating func restoreCheckpoint(_ data: Data, linkID: UInt64, tick: UInt64,
            upstream first: Roster, downstream last: Roster) throws -> Report {
            guard upstream.lastTick == nil, downstream.lastTick == nil else { throw Failure.invalidTick }
            let a = try upstream.checkpointSize(occupied: first.occupied.count, waiting: first.waiting.count)
            let b = try downstream.checkpointSize(occupied: last.occupied.count, waiting: last.waiting.count)
            let expected = header(linkID: linkID)
            guard data.count == expected.count + a + b, data.starts(with: expected)
            else { throw Failure.invalidConfiguration }

            var source = upstream
            var destination = downstream
            _ = try source.restoreCheckpoint(data.dropFirst(expected.count).prefix(a), junctionID: 0,
                tick: tick, occupied: first.occupied, waiting: first.waiting)
            _ = try destination.restoreCheckpoint(data.suffix(b), junctionID: 1,
                tick: tick, occupied: last.occupied, waiting: last.waiting)

            let receivers = last.occupied + last.waiting
            let all = first.occupied + first.waiting + receivers
            let incoming = receivers.filter { $0.movement == receiving }
            let holders = first.occupied.filter { $0.movement == departure } + incoming
            // Even a tick-zero departure needs a later tick to reach the private lane.
            guard !destination.queue.contains(where: { $0.movement.id == receiving && $0.since == 0 }),
                  !destination.active.contains(where: { $0.movement == receiving && $0.tick == 0 }),
                  Set(all.map(\.agent)).count == all.count, holders.count <= 1,
                  receivers.count - incoming.count < destination.capacity else { throw Failure.invalidRequest }
            upstream = source
            downstream = destination
            return Report(upstream: source.report(tick: tick, admitted: []),
                          downstream: destination.report(tick: tick, admitted: []),
                          reservedBy: holders.first?.agent, transferred: nil)
        }

        /// A vehicle owns the link from departure admission through downstream
        /// clearance. Reopen on the following tick, never during that clearance.
        public mutating func advance(tick: UInt64, upstream first: Input, downstream last: Input) throws -> Report {
            guard first.arrivals.count <= upstream.capacity, last.arrivals.count <= downstream.capacity,
                  last.cancelled.count <= downstream.queue.count else { throw Failure.capacity }
            var ids = Set(upstream.active.map(\.agent) + upstream.queue.map(\.agent))
            ids.formUnion(downstream.active.map(\.agent))
            ids.formUnion(downstream.queue.map(\.agent))
            guard first.arrivals.allSatisfy({ ids.insert($0.agent).inserted }),
                  last.arrivals.allSatisfy({ $0.movement != receiving && ids.insert($0.agent).inserted })
            else { throw Failure.invalidRequest }

            let waiting = downstream.queue.first { $0.movement.id == receiving }
            if let waiting, last.cancelled.contains(waiting.agent) { throw Failure.invalidRelease }
            let occupied = waiting != nil || downstream.active.contains { $0.movement == receiving }
            let departing = upstream.active.first { $0.movement == departure }
            var green = first.green
            if occupied || departing != nil {
                // Validate before masking so duplicate or oversized signals cannot disappear.
                guard green.count <= upstream.movements.count, Set(green).count == green.count
                else { throw Failure.invalidSignal }
                green.removeAll { $0 == departure }
            }

            var source = upstream
            var destination = downstream
            let a = try source.advance(tick: tick, green: green, obstructedZones: first.obstructedZones,
                                       arrivals: first.arrivals, checking: first.exits, cancelled: first.cancelled)
            var arrivals = last.arrivals
            var transferred: UInt64?
            if let departing, !a.active.contains(departing) {
                transferred = departing.agent
                arrivals.append(Request(agent: departing.agent, movement: receiving))
            }
            let b = try destination.advance(tick: tick, green: last.green, obstructedZones: last.obstructedZones,
                                            arrivals: arrivals, checking: last.exits, cancelled: last.cancelled)
            let receiver = destination.queue.first { $0.movement.id == receiving }?.agent
                ?? b.active.first { $0.movement == receiving }?.agent
            guard receiver != nil || b.active.count + b.waiting.count < destination.capacity
            else { throw Failure.capacity }

            upstream = source
            downstream = destination
            return Report(upstream: a, downstream: b,
                          reservedBy: receiver ?? a.active.first { $0.movement == departure }?.agent,
                          transferred: transferred)
        }
    }
}
