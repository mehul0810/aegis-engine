/// Optional local two-peer scene-state replication over LocalPeerSession's
/// existing authority, membership, topic and tick gate. The trusted consumer
/// chooses a bounded interest set; numeric keys represent game-owned state,
/// not engine object pointers or commands. No external transport is provided.
public final class LocalSceneReplication {
    public static let maximumRecords = 64
    public static let maximumChanges = 2 * maximumRecords
    public static let wireVersion: UInt8 = 2
    private static let headerBytes = 24
    private static let changeBytes = 13
    public static let maximumPayloadBytes = headerBytes + maximumChanges * changeBytes

    public enum Failure: Error, Equatable {
        case malformed, unsupportedVersion, missingBaseline, predictionUnavailable
    }
    public enum Kind: UInt8, Equatable, Sendable { case full = 0, incremental = 1 }

    public struct Record: Equatable, Sendable {
        public let key: UInt64
        public let value: Int32
        public init(key: UInt64, value: Int32) { self.key = key; self.value = value }
    }

    public struct State: Equatable, Sendable {
        public let records: [Record]

        /// Bound before sorting or building auxiliary sets.
        public init?(records: [Record]) {
            guard records.count <= LocalSceneReplication.maximumRecords,
                  records.allSatisfy({ $0.key != 0 }),
                  Set(records.map(\.key)).count == records.count else { return nil }
            self.records = records.sorted { $0.key < $1.key }
        }

        public func value(for key: UInt64) -> Int32? {
            records.first(where: { $0.key == key })?.value
        }
    }

    private enum Change {
        case set(Record)
        case remove(UInt64)

        var key: UInt64 {
            switch self {
            case let .set(record): record.key
            case let .remove(key): key
            }
        }
    }

    /// Out-of-band local membership provenance plus the immutable payload.
    /// Bytes cannot reconstruct this capability or authorize a receipt.
    public struct Packet {
        public let bytes: [UInt8]
        public let kind: Kind
        public let tick: UInt64
        public let baseTick: UInt64?
        fileprivate let envelope: LocalPeerSession.Packet
    }

    private struct Published {
        let tick: UInt64
        let state: State
    }

    private let session: LocalPeerSession
    private var sent: Published?
    private var confirmed: Published?
    private var prediction: State?
    // The wrapped scalar payload is an internal receipt marker, not a scene
    // value. Do not mix other scalar publishers/consumers on this session.
    private static let marker: Int32 = 0x41565332

    public init(session: LocalPeerSession) { self.session = session }

    /// A leave or timeout clears the underlying receipt, making old scene
    /// and speculative values inaccessible immediately, even before rejoin.
    public var authoritativeState: State? {
        guard session.phase == .playing, let confirmed,
              confirmed.tick == session.acceptedTick else { return nil }
        return confirmed.state
    }

    public var replicaState: State? {
        guard let state = authoritativeState else { return nil }
        return prediction ?? state
    }

    public var acceptedTick: UInt64? {
        authoritativeState == nil ? nil : confirmed?.tick
    }

    /// Current interest-scoped snapshot. Select just the game-owned records
    /// visible to the subscribed peer (up to maximumRecords), not the total
    /// world. Incremental frames reference the previous issued snapshot; if
    /// that frame was lost, send a full frame on a later tick. A first frame
    /// or a reconnected pair without a receipt always sends a full snapshot.
    /// A smaller full frame is preferred over a larger incremental frame.
    /// Opt into automatic recovery when this trusted in-process owner needs
    /// the next admitted frame to independently repair a lost transmission.
    /// A pending unconfirmed issuance then forces a full frame without relying
    /// on its eventual delivery. This is not remote acknowledgement routing.
    public func publish(_ state: State, by authority: LocalPeerSession.Member,
                        topic: UInt32, forceFull: Bool = false, recoverUnconfirmed: Bool = false) throws -> Packet {
        var changes = state.records.map { Change.set($0) }
        var kind = Kind.full
        var baseTick: UInt64?
        if !forceFull, authoritativeState != nil, let sent,
           !recoverUnconfirmed || sent.tick == acceptedTick {
            let delta = Self.difference(from: sent.state, to: state)
            if delta.count < changes.count {
                changes = delta
                kind = .incremental
                baseTick = sent.tick
            }
        }
        let tick = session.tick
        let bytes = Self.encode(topic: topic, tick: tick, base: baseTick, kind: kind, changes: changes)
        // If the underlying authority gate rejects, the last issued snapshot
        // remains intact. Successful issuance consumes exactly one tick.
        let envelope = try session.publish(by: authority, topic: topic, value: Self.marker)
        sent = Published(tick: tick, state: state)
        return Packet(bytes: bytes, kind: kind, tick: tick, baseTick: baseTick, envelope: envelope)
    }

    /// Game-owned speculative values may be displayed only after receipt of
    /// a current authoritative baseline. They never become the delta base.
    public func predict(_ state: State, by member: LocalPeerSession.Member) throws {
        guard authoritativeState != nil else { throw Failure.predictionUnavailable }
        try session.predict(Self.marker, by: member)
        prediction = state
    }

    /// Stage the decoded replacement against the authoritative state before
    /// advancing the underlying receipt or dropping prediction. Corrupt,
    /// unauthorized, stale or missing-base frames cannot partially apply.
    /// A full frame replaces the whole interest set, including removals.
    public func reconcile(_ packet: Packet, received bytes: [UInt8],
                          by member: LocalPeerSession.Member) throws {
        try session.validateReceipt(packet.envelope, received: packet.envelope.bytes, by: member)
        guard (Self.headerBytes...Self.maximumPayloadBytes).contains(bytes.count) else {
            throw Failure.malformed
        }
        guard bytes[0] == Self.wireVersion else { throw Failure.unsupportedVersion }
        guard bytes == packet.bytes else { throw Failure.malformed }
        let changes = try Self.decode(bytes, topic: session.topic, packet: packet)
        let staged: State
        switch packet.kind {
        case .full:
            let records = changes.compactMap { change -> Record? in
                if case let .set(record) = change { return record }
                return nil
            }
            guard records.count == changes.count, let state = State(records: records) else {
                throw Failure.malformed
            }
            staged = state
        case .incremental:
            guard let baseTick = packet.baseTick, let old = authoritativeState,
                  baseTick == acceptedTick else { throw Failure.missingBaseline }
            var values = Dictionary(uniqueKeysWithValues: old.records.map { ($0.key, $0.value) })
            for change in changes {
                switch change {
                case let .set(record): values[record.key] = record.value
                case let .remove(key):
                    guard values.removeValue(forKey: key) != nil else { throw Failure.malformed }
                }
            }
            guard values.count <= Self.maximumRecords,
                  let state = State(records: values.map { Record(key: $0.key, value: $0.value) })
            else { throw Failure.malformed }
            staged = state
        }
        // Single-executor, no intervening callbacks. Only this final commit
        // mutates the underlying membership receipt or accepted tick.
        try session.reconcile(packet.envelope, received: packet.envelope.bytes, by: member)
        confirmed = Published(tick: packet.tick, state: staged)
        prediction = nil
    }

    private static func difference(from previous: State, to next: State) -> [Change] {
        let old = Dictionary(uniqueKeysWithValues: previous.records.map { ($0.key, $0.value) })
        let new = Dictionary(uniqueKeysWithValues: next.records.map { ($0.key, $0.value) })
        var changes = previous.records.compactMap { new[$0.key] == nil ? Change.remove($0.key) : nil }
        changes += next.records.compactMap { old[$0.key] != $0.value ? Change.set($0) : nil }
        return changes.sorted { $0.key < $1.key }
    }

    private static func encode(topic: UInt32, tick: UInt64, base: UInt64?, kind: Kind,
                               changes: [Change]) -> [UInt8] {
        var bytes: [UInt8] = [wireVersion, kind.rawValue]
        bytes.reserveCapacity(headerBytes + changeBytes * changes.count)
        withUnsafeBytes(of: topic.bigEndian) { bytes.append(contentsOf: $0) }
        withUnsafeBytes(of: tick.bigEndian) { bytes.append(contentsOf: $0) }
        withUnsafeBytes(of: (base ?? 0).bigEndian) { bytes.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt16(changes.count).bigEndian) { bytes.append(contentsOf: $0) }
        for change in changes {
            let value: Int32
            switch change {
            case let .set(record): bytes.append(0); value = record.value
            case .remove: bytes.append(1); value = 0
            }
            withUnsafeBytes(of: change.key.bigEndian) { bytes.append(contentsOf: $0) }
            withUnsafeBytes(of: value.bigEndian) { bytes.append(contentsOf: $0) }
        }
        return bytes
    }

    private static func decode(_ bytes: [UInt8], topic: UInt32, packet: Packet) throws -> [Change] {
        func integer(_ start: Int, _ count: Int) -> UInt64 {
            bytes[start..<(start + count)].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        }
        let validBase = packet.kind == .full ? packet.baseTick == nil
            : (packet.baseTick.map { $0 < packet.tick } ?? false)
        guard bytes[1] == packet.kind.rawValue, integer(2, 4) == UInt64(topic),
              integer(6, 8) == packet.tick, integer(14, 8) == (packet.baseTick ?? 0),
              validBase else { throw Failure.malformed }
        let count = Int(integer(22, 2))
        guard count <= maximumChanges, bytes.count == headerBytes + changeBytes * count else {
            throw Failure.malformed
        }
        if packet.kind == .full && count > maximumRecords { throw Failure.malformed }
        var changes = [Change]()
        changes.reserveCapacity(count)
        var previous: UInt64 = 0
        for index in 0..<count {
            let offset = headerBytes + index * changeBytes
            let key = integer(offset + 1, 8)
            let value = Int32(bitPattern: UInt32(integer(offset + 9, 4)))
            guard key > previous else { throw Failure.malformed }
            previous = key
            switch bytes[offset] {
            case 0: changes.append(.set(Record(key: key, value: value)))
            case 1 where packet.kind == .incremental && value == 0: changes.append(.remove(key))
            default: throw Failure.malformed
            }
        }
        return changes
    }
}

/// Bounded local mailbox; like LocalPacketQueue, it allows explicit delay,
/// reorder and loss controls. Keep this transport on the host executor.
public struct LocalScenePacketQueue {
    public enum Failure: Error, Equatable { case full, invalidIndex }
    public static let capacity = 4
    private var packets: [LocalSceneReplication.Packet] = []

    public init() {}
    public var count: Int { packets.count }
    /// Logical scene payload bytes; excludes local envelope and allocator overhead.
    public var payloadBytes: Int { packets.reduce(0) { $0 + $1.bytes.count } }

    public mutating func enqueue(_ packet: LocalSceneReplication.Packet) throws {
        guard packets.count < Self.capacity else { throw Failure.full }
        packets.append(packet)
    }

    public mutating func take(at index: Int = 0) throws -> LocalSceneReplication.Packet {
        guard packets.indices.contains(index) else { throw Failure.invalidIndex }
        return packets.remove(at: index)
    }

    public mutating func clear() { packets.removeAll(keepingCapacity: true) }
}
