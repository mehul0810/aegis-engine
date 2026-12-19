import Foundation

/// A bounded, caller-owned group of changed entities. Each page has an exclusive
/// checkpoint directory. The consumer owns ID allocation and the meaning of each scalar.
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
    public let region: UInt64
    /// Current tick. Events due at this tick can remain during partial advancement.
    public private(set) var tick: UInt64
    public private(set) var deltas: [UInt64: Delta] = [:]
    public private(set) var pending: [Event] = []
    public private(set) var lastIssuedID: UInt64 = 0

    public init(region: UInt64, tick: UInt64) {
        self.region = region
        self.tick = tick
    }

    public mutating func set(entity: UInt64, cell: UInt64, value: Int64) throws {
        guard deltas.count < Self.maximumDeltas || deltas[entity] != nil else { throw Failure.capacity }
        deltas[entity] = Delta(cell: cell, value: value)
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

    private func encoded() -> Data {
        var bytes = Self.v2
        func write(_ word: UInt64) {
            withUnsafeBytes(of: word.bigEndian) { bytes.append(contentsOf: $0) }
        }
        write(region)
        write(tick)
        write(UInt64(deltas.count))
        write(lastIssuedID)
        write(UInt64(pending.count))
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
        return bytes
    }

    private static func decode(_ bytes: Data, region: UInt64) throws -> Self {
        let legacy = bytes.starts(with: v1)
        let header = legacy ? 32 : 48
        guard (legacy || bytes.starts(with: v2)), bytes.count >= header else { throw Failure.invalid }
        var offset = bytes.startIndex + 8
        func read() -> UInt64 {
            defer { offset += 8 }
            return bytes[offset..<(offset + 8)].reduce(0) { ($0 << 8) | UInt64($1) }
        }
        guard read() == region else { throw Failure.wrongRegion }
        var page = Self(region: region, tick: read())
        let entities = read()
        page.lastIssuedID = legacy ? 0 : read()
        let events = legacy ? 0 : read()
        guard entities <= UInt64(maximumDeltas), events <= UInt64(maximumPending),
              bytes.count == header + Int(entities) * 24 + Int(events) * 32 else { throw Failure.invalid }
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
        return page
    }
}
