import CryptoKit
import Foundation

/// Bounded, versioned keyboard transitions for a fixed-tick consumer. Build and asset
/// identifiers are caller-owned opaque bytes; they are compared, not authenticated.
public struct ReplayInputBundle: Sendable {
    public enum Failure: Error, Equatable { case malformed, incompatible, bounds }
    public struct Event: Equatable, Sendable {
        public let tick: UInt32
        public let key: UInt16
        public let down: Bool
        public init(tick: UInt32, key: UInt16, down: Bool) {
            self.tick = tick; self.key = key; self.down = down
        }
    }
    public static let maximumTicks: UInt32 = 36_000
    public static let maximumEvents = 8_192
    private static let headerBytes = 76
    private static let eventBytes = 7
    private static let checksumBytes = 32
    private static let magic: [UInt8] = [65, 69, 71, 82, 80, 76, 48, 49] // AEGRPL01
    public let engineID: [UInt8]
    public let assetID: [UInt8]
    public let tickRate: UInt16
    public let tickCount: UInt32
    public let seed: UInt64
    public let events: [Event]

    public init(engineID: [UInt8], assetID: [UInt8], tickRate: UInt16, tickCount: UInt32,
                seed: UInt64, events: [Event]) throws {
        guard engineID.count == 20, assetID.count == 32, (1...240).contains(tickRate),
              (1...Self.maximumTicks).contains(tickCount), events.count <= Self.maximumEvents else {
            throw Failure.bounds
        }
        var previous: UInt32 = 0
        var perTick = 0
        for event in events {
            guard event.tick > 0, event.tick <= tickCount, event.tick >= previous else { throw Failure.malformed }
            perTick = event.tick == previous ? perTick + 1 : 1
            guard perTick <= ActionInput<UInt8>.maximumEventsPerTick else { throw Failure.bounds }
            previous = event.tick
        }
        self.engineID = engineID; self.assetID = assetID; self.tickRate = tickRate
        self.tickCount = tickCount; self.seed = seed; self.events = events
    }

    /// A complete value is validated before it can affect an input consumer.
    public init(data: Data, expectedEngineID: [UInt8], expectedAssetID: [UInt8]) throws {
        guard data.count >= Self.headerBytes + Self.checksumBytes,
              data.count <= Self.headerBytes + Self.maximumEvents * Self.eventBytes + Self.checksumBytes
        else { throw Failure.bounds }
        let bytes = [UInt8](data)
        guard SHA256.hash(data: data.dropLast(Self.checksumBytes)).elementsEqual(bytes.suffix(Self.checksumBytes))
        else { throw Failure.malformed }
        guard Array(bytes[0..<8]) == Self.magic else { throw Failure.malformed }
        var offset = 8
        func read(_ count: Int) -> UInt64 {
            var value: UInt64 = 0
            for _ in 0..<count { value = (value << 8) | UInt64(bytes[offset]); offset += 1 }
            return value
        }
        let engine = Array(bytes[offset..<(offset + 20)]); offset += 20
        let asset = Array(bytes[offset..<(offset + 32)]); offset += 32
        guard engine == expectedEngineID, asset == expectedAssetID else { throw Failure.incompatible }
        let rate = UInt16(read(2)); let ticks = UInt32(read(4)); let count = Int(read(2))
        guard count <= Self.maximumEvents, bytes.count == Self.headerBytes + count * Self.eventBytes + Self.checksumBytes
        else { throw Failure.malformed }
        let seed = read(8)
        var events: [Event] = []; events.reserveCapacity(count)
        for _ in 0..<count {
            let tick = UInt32(read(4)); let key = UInt16(read(2)); let flag = read(1)
            guard flag <= 1 else { throw Failure.malformed }
            events.append(Event(tick: tick, key: key, down: flag == 1))
        }
        try self.init(engineID: engine, assetID: asset, tickRate: rate, tickCount: ticks, seed: seed, events: events)
    }

    public func encoded() -> Data {
        var bytes = Self.magic + engineID + assetID
        func append(_ value: UInt64, _ count: Int) {
            for shift in (0..<count).reversed() { bytes.append(UInt8(truncatingIfNeeded: value >> (shift * 8))) }
        }
        append(UInt64(tickRate), 2); append(UInt64(tickCount), 4); append(UInt64(events.count), 2); append(seed, 8)
        for event in events { append(UInt64(event.tick), 4); append(UInt64(event.key), 2); append(event.down ? 1 : 0, 1) }
        bytes.append(contentsOf: SHA256.hash(data: bytes))
        return Data(bytes)
    }

    /// Single forward-only owner. Empty ticks still advance the caller's input state.
    public struct Cursor: Sendable {
        private let bundle: ReplayInputBundle
        private var index = 0
        public private(set) var nextTick: UInt32 = 1
        public init(_ bundle: ReplayInputBundle) { self.bundle = bundle }

        public mutating func advance<Action>(_ input: inout ActionInput<Action>) throws -> ActionInput<Action>.Snapshot?
        where Action: Hashable & Sendable {
            guard nextTick <= bundle.tickCount else { return nil }
            var end = index
            while end < bundle.events.count && bundle.events[end].tick == nextTick { end += 1 }
            let batch = bundle.events[index..<end].map { ActionInputEvent.key($0.key, down: $0.down) }
            let snapshot = try input.advance(batch)
            index = end
            nextTick += 1
            return snapshot
        }
    }
}
