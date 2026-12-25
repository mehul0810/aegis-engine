/// A bounded, optional local retry outbox over LocalAchievementService.
/// The consumer owns local achievement eligibility, persistence and consent;
/// no service is registered, contacted or scheduled by creating an outbox.
/// The trusted owner uses this on one serialized executor outside gameplay.
public final class LocalAchievementOutbox {
    public static let maximumCapacity = 256
    public static let maximumBatch = 16

    public enum Failure: Error, Equatable {
        case invalidAchievement, full, invalidBatch, busy
    }

    public enum Admission: Equatable, Sendable {
        case queued, alreadyPending, alreadyAcknowledged
    }

    public enum StopReason: Equatable, Sendable {
        case empty, batchLimit, offline, wrongIdentity, adapterFailure
    }

    public struct FlushReport: Equatable, Sendable {
        public let acknowledged: [UInt32]
        public let pendingCount: Int
        public let stopReason: StopReason
    }

    private let identity: LocalPeerIdentity
    private let capacity: Int
    private var queue = [UInt32]()
    private var completed = Set<UInt32>()
    private var flushing = false

    public init?(identity: LocalPeerIdentity, capacity: Int) {
        guard (1...Self.maximumCapacity).contains(capacity) else { return nil }
        self.identity = identity
        self.capacity = capacity
    }

    public var pendingCount: Int { queue.count }
    public var acknowledgedCount: Int { completed.count }

    /// Stage a game-authorized local event without requiring a service.
    /// Capacity includes both pending and acknowledged IDs so deduplication
    /// cannot grow without bound. Completing an event does not free a new ID.
    @discardableResult
    public func record(_ achievement: UInt32) throws -> Admission {
        guard !flushing else { throw Failure.busy }
        guard achievement != 0 else { throw Failure.invalidAchievement }
        if completed.contains(achievement) { return .alreadyAcknowledged }
        if queue.contains(achievement) { return .alreadyPending }
        guard queue.count + completed.count < capacity else { throw Failure.full }
        queue.append(achievement)
        return .queued
    }

    /// Explicit drain only. A missing or failed optional adapter leaves the
    /// failed and later entries pending, permitting offline gameplay. Earlier
    /// acknowledged entries remain committed. Retry in FIFO order on a future
    /// caller-selected wake; a throwing adapter might already have executed
    /// its side effect and must provide its own idempotency if applicable.
    public func flush(using service: (any LocalAchievementService)?,
                      maximumDeliveries: Int) throws -> FlushReport {
        guard !flushing else { throw Failure.busy }
        guard (1...Self.maximumBatch).contains(maximumDeliveries) else { throw Failure.invalidBatch }
        guard !queue.isEmpty else {
            return FlushReport(acknowledged: [], pendingCount: 0, stopReason: .empty)
        }
        guard let service else {
            return FlushReport(acknowledged: [], pendingCount: queue.count, stopReason: .offline)
        }
        flushing = true
        defer { flushing = false }
        guard service.identity === identity else {
            return FlushReport(acknowledged: [], pendingCount: queue.count, stopReason: .wrongIdentity)
        }
        var acknowledged = [UInt32]()
        var stopped: StopReason?
        for _ in 0..<min(maximumDeliveries, queue.count) {
            let id = queue[0]
            // Preserve the existing object-identity check for every call.
            // The busy guard blocks reentrant mutation by a trusted adapter.
            do {
                guard try identity.unlock(id, using: service) else {
                    stopped = .offline
                    break
                }
            } catch {
                // The adapter could have thrown any error (or changed its
                // identity). Do not infer success or error provenance.
                stopped = .adapterFailure
                break
            }
            queue.removeFirst()
            completed.insert(id)
            acknowledged.append(id)
        }
        return FlushReport(acknowledged: acknowledged, pendingCount: queue.count,
                           stopReason: stopped ?? (queue.isEmpty ? .empty : .batchLimit))
    }
}
