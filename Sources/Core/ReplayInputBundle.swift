import CryptoKit
import Foundation

/// Bounded, versioned fixed-tick input transitions. Build and asset identifiers are
/// caller-owned opaque bytes; they are compared, not authenticated.
public struct ReplayInputBundle: Sendable {
    public enum Failure: Error, Equatable { case malformed, incompatible, bounds }

    /// Keyboard transition retained for source compatibility with version 1 callers.
    public struct Event: Equatable, Sendable {
        public let tick: UInt32
        public let key: UInt16
        public let down: Bool
        public init(tick: UInt32, key: UInt16, down: Bool) {
            self.tick = tick; self.key = key; self.down = down
        }
    }

    /// Ordered, normalized transitions passed to the existing ActionInput reducer.
    public enum InputEvent: Equatable, Sendable {
        case key(tick: UInt32, key: UInt16, down: Bool)
        case controllerConnection(tick: UInt32, device: UInt8, connected: Bool)
        case controllerButton(tick: UInt32, device: UInt8, code: UInt16, down: Bool)
        case controllerAxis(tick: UInt32, device: UInt8, code: UInt16, value: Float)

        fileprivate var tick: UInt32 {
            switch self {
            case let .key(tick, _, _), let .controllerConnection(tick, _, _),
                 let .controllerButton(tick, _, _, _), let .controllerAxis(tick, _, _, _):
                tick
            }
        }

        fileprivate var actionEvent: ActionInputEvent {
            switch self {
            case let .key(_, key, down):
                .key(key, down: down)
            case let .controllerConnection(_, device, connected):
                connected ? .connected(device) : .disconnected(device)
            case let .controllerButton(_, device, code, down):
                .button(device: device, code: code, down: down)
            case let .controllerAxis(_, device, code, value):
                .axis(device: device, code: code, value: value)
            }
        }
    }

    public static let maximumTicks: UInt32 = 36_000
    public static let maximumEvents = 8_192
    /// Maximum size of a version 2 bundle containing 8,192 largest-width records.
    public static let maximumEncodedBytes = 98_412
    private static let headerBytes = 76
    private static let legacyEventBytes = 7
    private static let checksumBytes = 32
    private static let magicV1 = Array("AEGRPL01".utf8)
    private static let magicV2 = Array("AEGRPL02".utf8)

    public let engineID: [UInt8]
    public let assetID: [UInt8]
    public let tickRate: UInt16
    public let tickCount: UInt32
    public let seed: UInt64
    /// Keyboard-only view retained for source compatibility. Use inputEvents for mixed traces.
    public let events: [Event]
    public let inputEvents: [InputEvent]

    /// Creates a version 1 keyboard-only bundle with the original source and wire shape.
    public init(engineID: [UInt8], assetID: [UInt8], tickRate: UInt16, tickCount: UInt32,
                seed: UInt64, events: [Event]) throws {
        guard events.count <= Self.maximumEvents else { throw Failure.bounds }
        try self.init(engineID: engineID, assetID: assetID, tickRate: tickRate, tickCount: tickCount,
                      seed: seed, inputEvents: events.map {
                          .key(tick: $0.tick, key: $0.key, down: $0.down)
                      })
    }

    /// Creates a mixed keyboard/controller trace. Controller axis values must already be
    /// normalized to the inclusive range [-1, 1].
    public init(engineID: [UInt8], assetID: [UInt8], tickRate: UInt16, tickCount: UInt32,
                seed: UInt64, inputEvents: [InputEvent]) throws {
        guard engineID.count == 20, assetID.count == 32, (1...240).contains(tickRate),
              (1...Self.maximumTicks).contains(tickCount), inputEvents.count <= Self.maximumEvents else {
            throw Failure.bounds
        }
        var previous: UInt32 = 0
        var perTick = 0
        for event in inputEvents {
            guard event.tick > 0, event.tick <= tickCount, event.tick >= previous else {
                throw Failure.malformed
            }
            if case let .controllerAxis(_, _, _, value) = event,
               (!value.isFinite || value < -1 || value > 1) {
                throw Failure.malformed
            }
            perTick = event.tick == previous ? perTick + 1 : 1
            guard perTick <= ActionInput<UInt8>.maximumEventsPerTick else { throw Failure.bounds }
            previous = event.tick
        }
        self.engineID = engineID; self.assetID = assetID; self.tickRate = tickRate
        self.tickCount = tickCount; self.seed = seed
        self.inputEvents = inputEvents
        self.events = inputEvents.compactMap {
            guard case let .key(tick, key, down) = $0 else { return nil }
            return Event(tick: tick, key: key, down: down)
        }
    }

    /// A complete bundle is validated before it can affect an input consumer.
    /// Version 1 keyboard traces remain readable; version 2 adds controller events.
    public init(data: Data, expectedEngineID: [UInt8], expectedAssetID: [UInt8]) throws {
        guard data.count >= Self.headerBytes + Self.checksumBytes,
              data.count <= Self.maximumEncodedBytes else { throw Failure.bounds }
        let bytes = [UInt8](data)
        guard SHA256.hash(data: data.dropLast(Self.checksumBytes))
            .elementsEqual(bytes.suffix(Self.checksumBytes)) else { throw Failure.malformed }

        let version: Int
        if Array(bytes[0..<8]) == Self.magicV1 { version = 1 }
        else if Array(bytes[0..<8]) == Self.magicV2 { version = 2 }
        else { throw Failure.malformed }

        let payloadEnd = bytes.count - Self.checksumBytes
        var offset = 8
        func read(_ count: Int) throws -> UInt64 {
            guard count >= 0, offset <= payloadEnd, count <= payloadEnd - offset else {
                throw Failure.malformed
            }
            var value: UInt64 = 0
            for _ in 0..<count { value = (value << 8) | UInt64(bytes[offset]); offset += 1 }
            return value
        }
        let engine = Array(bytes[offset..<(offset + 20)]); offset += 20
        let asset = Array(bytes[offset..<(offset + 32)]); offset += 32
        guard engine == expectedEngineID, asset == expectedAssetID else { throw Failure.incompatible }
        let rate = UInt16(try read(2))
        let ticks = UInt32(try read(4))
        let count = Int(try read(2))
        guard count <= Self.maximumEvents else { throw Failure.bounds }
        let seed = try read(8)
        if version == 1,
           bytes.count != Self.headerBytes + count * Self.legacyEventBytes + Self.checksumBytes {
            throw Failure.malformed
        }

        var inputEvents: [InputEvent] = []
        inputEvents.reserveCapacity(count)
        for _ in 0..<count {
            let tick = UInt32(try read(4))
            if version == 1 {
                let key = UInt16(try read(2))
                let flag = try read(1)
                guard flag <= 1 else { throw Failure.malformed }
                inputEvents.append(.key(tick: tick, key: key, down: flag == 1))
                continue
            }

            switch UInt8(try read(1)) {
            case 0:
                let key = UInt16(try read(2))
                let flag = try read(1)
                guard flag <= 1 else { throw Failure.malformed }
                inputEvents.append(.key(tick: tick, key: key, down: flag == 1))
            case 1:
                let device = UInt8(try read(1))
                let flag = try read(1)
                guard flag <= 1 else { throw Failure.malformed }
                inputEvents.append(.controllerConnection(tick: tick, device: device, connected: flag == 1))
            case 2:
                let device = UInt8(try read(1))
                let code = UInt16(try read(2))
                let flag = try read(1)
                guard flag <= 1 else { throw Failure.malformed }
                inputEvents.append(.controllerButton(tick: tick, device: device, code: code, down: flag == 1))
            case 3:
                let device = UInt8(try read(1))
                let code = UInt16(try read(2))
                let value = Float(bitPattern: UInt32(try read(4)))
                guard value.isFinite, value >= -1, value <= 1 else { throw Failure.malformed }
                inputEvents.append(.controllerAxis(tick: tick, device: device, code: code, value: value))
            default:
                throw Failure.malformed
            }
        }
        guard offset == payloadEnd else { throw Failure.malformed }
        try self.init(engineID: engine, assetID: asset, tickRate: rate, tickCount: ticks,
                      seed: seed, inputEvents: inputEvents)
    }

    /// Keyboard-only bundles keep the exact version 1 bytes. Any controller event uses
    /// version 2, preserving original order within each tick.
    public func encoded() -> Data {
        let version1 = inputEvents.allSatisfy {
            if case .key = $0 { return true }
            return false
        }
        var bytes = (version1 ? Self.magicV1 : Self.magicV2) + engineID + assetID
        func append(_ value: UInt64, _ count: Int) {
            for shift in (0..<count).reversed() {
                bytes.append(UInt8(truncatingIfNeeded: value >> (shift * 8)))
            }
        }
        append(UInt64(tickRate), 2); append(UInt64(tickCount), 4)
        append(UInt64(inputEvents.count), 2); append(seed, 8)
        for event in inputEvents {
            append(UInt64(event.tick), 4)
            if version1 {
                guard case let .key(_, key, down) = event else { continue }
                append(UInt64(key), 2); append(down ? 1 : 0, 1)
                continue
            }
            switch event {
            case let .key(_, key, down):
                append(0, 1); append(UInt64(key), 2); append(down ? 1 : 0, 1)
            case let .controllerConnection(_, device, connected):
                append(1, 1); append(UInt64(device), 1); append(connected ? 1 : 0, 1)
            case let .controllerButton(_, device, code, down):
                append(2, 1); append(UInt64(device), 1); append(UInt64(code), 2); append(down ? 1 : 0, 1)
            case let .controllerAxis(_, device, code, value):
                append(3, 1); append(UInt64(device), 1); append(UInt64(code), 2)
                append(UInt64(value.bitPattern), 4)
            }
        }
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
            while end < bundle.inputEvents.count && bundle.inputEvents[end].tick == nextTick { end += 1 }
            let batch = bundle.inputEvents[index..<end].map(\.actionEvent)
            let snapshot = try input.advance(batch)
            index = end
            nextTick += 1
            return snapshot
        }
    }
}
