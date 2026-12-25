/// The host creates each identity once and hands it only to its approved local client.
/// Matching the numeric label alone does not grant access.
public final class LocalPeerIdentity {
    public let id: UInt64

    public init?(id: UInt64) {
        guard id != 0 else { return nil }
        self.id = id
    }
}

/// Single-executor lobby. The trusted host owns this object and the tick clock.
/// Use RuntimeSession<LocalPeerSession> for one active lobby per owner.
public final class LocalPeerSession {
    public enum Phase { case lobby, playing, closed }
    public enum Failure: Error, Equatable {
        case closed, unauthorized, duplicate, invalidTime, disconnected
        case notSubscribed, tickOccupied, malformed, unsupportedVersion, stale
    }

    /// A new reference is minted for every admission, including reconnects.
    public final class Member {
        public let id: UInt64
        fileprivate init(_ id: UInt64) { self.id = id }
    }

    private struct Slot {
        let identity: LocalPeerIdentity
        var member: Member?
        var lastSeen: UInt64 = 0
    }

    private var authority: Slot
    private var replica: Slot
    private let timeout: UInt64
    public let topic: UInt32
    public private(set) var tick: UInt64 = 0
    public private(set) var phase: Phase = .lobby
    private var published: UInt64?
    public private(set) var acceptedTick: UInt64?
    public private(set) var replicaValue: Int32?
    public var memberCount: Int { (authority.member == nil ? 0 : 1) + (replica.member == nil ? 0 : 1) }

    public init?(authority: LocalPeerIdentity, replica: LocalPeerIdentity, topic: UInt32, timeoutTicks: UInt64) {
        guard authority.id != replica.id, topic != 0, (1...3600).contains(timeoutTicks) else { return nil }
        self.authority = Slot(identity: authority)
        self.replica = Slot(identity: replica)
        self.topic = topic
        timeout = timeoutTicks
    }

    public func join(_ identity: LocalPeerIdentity) throws -> Member {
        guard phase != .closed else { throw Failure.closed }
        let slot: ReferenceWritableKeyPath<LocalPeerSession, Slot>
        if identity === authority.identity { slot = \.authority }
        else if identity === replica.identity { slot = \.replica }
        else { throw Failure.unauthorized }
        guard self[keyPath: slot].member == nil else { throw Failure.duplicate }
        let member = Member(identity.id)
        self[keyPath: slot] = Slot(identity: identity, member: member, lastSeen: tick)
        if memberCount == 2 { phase = .playing }
        return member
    }

    public func heartbeat(_ member: Member) throws {
        if member === authority.member { authority.lastSeen = tick }
        else if member === replica.member { replica.lastSeen = tick }
        else { throw Failure.unauthorized }
    }

    public func advance(to next: UInt64) throws {
        guard phase != .closed else { throw Failure.closed }
        guard next >= tick else { throw Failure.invalidTime }
        tick = next
        if tick - authority.lastSeen >= timeout { authority.member = nil }
        if tick - replica.lastSeen >= timeout { replica.member = nil }
        if memberCount < 2 { clearState() }
    }

    public func leave(_ member: Member) throws {
        if member === authority.member { authority.member = nil }
        else if member === replica.member { replica.member = nil }
        else { throw Failure.unauthorized }
        clearState()
    }

    private func clearState() {
        phase = .lobby
        acceptedTick = nil
        replicaValue = nil
    }

    public func close() {
        authority.member = nil
        replica.member = nil
        clearState()
        phase = .closed
    }

    /// Immutable local provenance travels out of band. The byte payload alone
    /// cannot authenticate a sender or admit a packet from another session.
    public struct Packet {
        public let bytes: [UInt8]
        fileprivate let source: Member
        fileprivate let destination: Member
        fileprivate let tick: UInt64
    }

    /// One issuance per tick, even if delivery fails or a client reconnects.
    public func publish(by sender: Member, topic: UInt32, value: Int32) throws -> Packet {
        guard phase == .playing, let destination = replica.member else { throw Failure.disconnected }
        guard sender === authority.member else { throw Failure.unauthorized }
        guard topic == self.topic else { throw Failure.notSubscribed }
        guard published != tick else { throw Failure.tickOccupied }
        var bytes: [UInt8] = [1]
        withUnsafeBytes(of: topic.bigEndian) { bytes.append(contentsOf: $0) }
        withUnsafeBytes(of: tick.bigEndian) { bytes.append(contentsOf: $0) }
        withUnsafeBytes(of: value.bigEndian) { bytes.append(contentsOf: $0) }
        published = tick
        return Packet(bytes: bytes, source: sender, destination: destination, tick: tick)
    }

    public func predict(_ value: Int32, by member: Member) throws {
        guard phase == .playing else { throw Failure.disconnected }
        guard member === replica.member else { throw Failure.unauthorized }
        replicaValue = value
    }

    /// Shared, read-only provenance and ordering gate for local payload paths.
    /// A caller must reconcile on the same executor after staging its payload.
    func validateReceipt(_ packet: Packet, received bytes: [UInt8], by member: Member) throws {
        guard phase == .playing else { throw Failure.disconnected }
        guard member === replica.member, packet.destination === member,
              packet.source === authority.member else { throw Failure.unauthorized }
        guard bytes.count == 17 else { throw Failure.malformed }
        guard bytes[0] == 1 else { throw Failure.unsupportedVersion }
        guard bytes == packet.bytes else { throw Failure.malformed }
        if let acceptedTick, packet.tick <= acceptedTick { throw Failure.stale }
    }

    /// Full snapshots tolerate holes. Late deliveries cannot roll back a newer value.
    public func reconcile(_ packet: Packet, received bytes: [UInt8], by member: Member) throws {
        try validateReceipt(packet, received: bytes, by: member)
        let bits = bytes[13...16].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        replicaValue = Int32(bitPattern: bits)
        acceptedTick = packet.tick
    }
}

/// The caller owns the link and drains or clears it on disconnect.
public protocol LocalPeerTransport {
    mutating func enqueue(_ packet: LocalPeerSession.Packet) throws
    mutating func take(at index: Int) throws -> LocalPeerSession.Packet
    mutating func clear()
}

public struct LocalPacketQueue: LocalPeerTransport {
    public enum Failure: Error, Equatable { case full, invalidIndex }
    private var packets: [LocalPeerSession.Packet] = []
    public var count: Int { packets.count }
    public init() {}

    public mutating func enqueue(_ packet: LocalPeerSession.Packet) throws {
        guard count < 4 else { throw Failure.full }
        packets.append(packet)
    }

    public mutating func take(at index: Int) throws -> LocalPeerSession.Packet {
        guard packets.indices.contains(index) else { throw Failure.invalidIndex }
        return packets.remove(at: index)
    }

    public mutating func clear() { packets.removeAll(keepingCapacity: true) }
}
