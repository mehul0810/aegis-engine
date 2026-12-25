/// Owns the complete lifetime of one optional local two-client session and
/// its bounded delivery queue. The trusted game host confines all calls to
/// one executor. There is no external connection or identity service.
public final class LocalPeerLobby {
    public enum Phase: Equatable, Sendable { case inactive, waitingForPair, active }
    public enum Failure: Error, Equatable { case inactive, invalidConfiguration, generationExhausted }

    public struct Status: Equatable, Sendable {
        public let phase: Phase
        /// Diagnostic start sequence, not a membership credential.
        public let generation: UInt64
        public let tick: UInt64?
        public let memberCount: Int
        public let queuedDeliveries: Int
        public let acceptedTick: UInt64?
        public let replicaValue: Int32?
    }

    private let owner = RuntimeSession<LocalPeerSession>()
    private var queue = LocalPacketQueue()
    private var generation: UInt64 = 0

    public init() {}

    public var status: Status {
        guard let session = owner.resource else {
            return Status(phase: .inactive, generation: generation, tick: nil, memberCount: 0,
                          queuedDeliveries: queue.count, acceptedTick: nil, replicaValue: nil)
        }
        return Status(phase: session.phase == .playing ? .active : .waitingForPair,
                      generation: generation, tick: session.tick, memberCount: session.memberCount,
                      queuedDeliveries: queue.count, acceptedTick: session.acceptedTick,
                      replicaValue: session.replicaValue)
    }

    /// Begin a fresh local session with the caller's two preapproved identities.
    /// Duplicate starts, invalid configuration and generation exhaustion leave
    /// the existing session and queue untouched.
    public func start(authority: LocalPeerIdentity, replica: LocalPeerIdentity,
                      topic: UInt32, timeoutTicks: UInt64) throws {
        guard generation < UInt64.max else { throw Failure.generationExhausted }
        _ = try owner.start {
            guard let session = LocalPeerSession(authority: authority, replica: replica,
                                                topic: topic, timeoutTicks: timeoutTicks) else {
                throw Failure.invalidConfiguration
            }
            return session
        }
        queue.clear()
        generation += 1
    }

    private func session() throws -> LocalPeerSession {
        guard let session = owner.resource else { throw Failure.inactive }
        return session
    }

    /// The underlying session mints a fresh reference on every successful
    /// admission, including reconnect. The identical approved identity object
    /// (not merely its numeric label) is required for reconnect.
    public func join(_ identity: LocalPeerIdentity) throws -> LocalPeerSession.Member {
        try session().join(identity)
    }

    public func heartbeat(_ member: LocalPeerSession.Member) throws {
        try session().heartbeat(member)
    }

    /// Observe the host's logical clock. Expiry is delegated to the existing
    /// session; clear any pending transport payloads before returning whenever
    /// a current membership expired. Invalid time leaves the queue untouched.
    public func advance(to tick: UInt64) throws {
        let session = try session()
        let before = session.memberCount
        try session.advance(to: tick)
        if session.memberCount < before { queue.clear() }
    }

    /// A successful departure invalidates the entire old pair's mailbox.
    /// An unauthorized departure cannot clear a valid pair's deliveries.
    public func leave(_ member: LocalPeerSession.Member) throws {
        try session().leave(member)
        queue.clear()
    }

    /// Mint a scalar snapshot through the existing authority/topic/tick gate.
    /// A full queue refuses the new packet without evicting valid older ones;
    /// the issued tick is consumed, matching LocalPeerSession's contract.
    public func publish(by sender: LocalPeerSession.Member, topic: UInt32, value: Int32) throws {
        let packet = try session().publish(by: sender, topic: topic, value: value)
        try queue.enqueue(packet)
    }

    /// Host-only fault-injection seam: removing index zero is normal ordered
    /// delivery; other indices model reordering, discarding models loss.
    /// Retained out-of-band packets still face membership checks on receipt.
    public func take(at index: Int = 0) throws -> LocalPeerSession.Packet {
        _ = try session()
        return try queue.take(at: index)
    }

    public func predict(_ value: Int32, by member: LocalPeerSession.Member) throws {
        try session().predict(value, by: member)
    }

    public func receive(_ packet: LocalPeerSession.Packet, received bytes: [UInt8],
                        by member: LocalPeerSession.Member) throws {
        try session().reconcile(packet, received: bytes, by: member)
    }

    /// Terminal for current members, but the owner remains reusable for a
    /// new start. Repeated shutdown has no effect and retains no deliveries.
    public func stop() {
        owner.stop { session in
            session.close()
            queue.clear()
        }
    }
}
