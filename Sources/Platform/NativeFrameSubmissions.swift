import AegisCore
import Foundation

/// Fixed-schema local diagnostics for native snapshot failures. Dynamic error descriptions
/// are intentionally omitted because renderer errors may contain consumer-owned identifiers.
struct NativeFrameFailureReceipt: Encodable, Equatable, Sendable {
    enum Kind: String, Encodable, Equatable, Sendable {
        case frameOperationFailed
        case renderTargetAllocationFailed
        case gpuCommandCompletionFailed
    }

    let schemaVersion: Int
    let kind: Kind

    init(kind: Kind) {
        schemaVersion = 1
        self.kind = kind
    }

    static func redactingFrameOperationError(_ error: any Error) -> Self {
        _ = error
        return Self(kind: .frameOperationFailed)
    }
}

struct NativeFrameSubmissionMetrics: Equatable, Sendable {
    let isClosed: Bool
    let reservedCount: Int
    let pendingCount: Int
    let submittedCount: UInt64
    let retiredCount: UInt64
    let failedCommitCount: UInt64
    let rejectedCount: UInt64
    let peakPendingCount: Int

    var hasGenerationOwners: Bool { reservedCount != 0 || pendingCount != 0 }
}

/// Up to three reusable admission slots owned by one native driver. Stop cancels reservations and
/// rejects new work; commit-in-progress and committed work remain counted until failure or GPU
/// completion.
final class NativeFrameSubmissions: @unchecked Sendable {
    // A ticket keeps this identity alive without retaining the driver or its resources.
    fileprivate final class Owner: Equatable, Sendable {
        static func == (lhs: Owner, rhs: Owner) -> Bool { lhs === rhs }
    }

    struct Ticket: Equatable, Sendable {
        fileprivate let owner: Owner
        let slot: Int
        fileprivate let serial: UInt64
    }

    private enum Slot {
        case free, reserved(UInt64), committing(UInt64), submitted(UInt64), reportingFailure
    }

    // Metal can complete on a different thread. Every mutable field is protected by this lock.
    static let capacity = 3
    private let lock = NSLock()
    private let completionGroup = DispatchGroup()
    private let retirementSignal = EngineRetirementSignal()
    private let owner = Owner()
    private let containGPUFailure: @Sendable () -> Void
    private var slots: [Slot]
    private var serial: UInt64 = 0
    private var closed = false
    private var submittedCount: UInt64 = 0
    private var retiredCount: UInt64 = 0
    private var failedCommitCount: UInt64 = 0
    private var failedGPUCompletionCount: UInt64 = 0
    private var rejectedCount: UInt64 = 0
    private var peakPendingCount = 0
    private var completionObserverRegistered = false
    private var completionObserverRegistrationCount = 0

    init(maximumInFlight: Int = NativeFrameSubmissions.capacity,
         containGPUFailure: @escaping @Sendable () -> Void = {}) {
        self.containGPUFailure = containGPUFailure
        // Public configuration validates this value before host startup.
        precondition((1...Self.capacity).contains(maximumInFlight))
        slots = Array(repeating: .free, count: maximumInFlight)
    }

    func reserve() -> Ticket? {
        lock.withLock {
            guard !closed, serial < UInt64.max,
                  let slot = slots.firstIndex(where: { if case .free = $0 { true } else { false } }) else {
                increment(&rejectedCount)
                return nil
            }
            serial += 1
            slots[slot] = .reserved(serial)
            return Ticket(owner: owner, slot: slot, serial: serial)
        }
    }

    func abandon(_ ticket: Ticket) {
        guard ticket.owner === owner else { return }
        lock.withLock {
            if case .reserved(ticket.serial) = slots[ticket.slot] { slots[ticket.slot] = .free }
        }
    }

    func submit(_ ticket: Ticket) -> Bool {
        guard ticket.owner === owner else {
            lock.withLock { increment(&rejectedCount) }
            return false
        }
        return lock.withLock {
            guard !closed, case .reserved(ticket.serial) = slots[ticket.slot] else {
                increment(&rejectedCount)
                return false
            }
            completionGroup.enter()
            slots[ticket.slot] = .submitted(ticket.serial)
            increment(&submittedCount)
            let pending = slots.reduce(into: 0) { count, slot in
                if case .committing = slot { count += 1 }
                if case .submitted = slot { count += 1 }
            }
            peakPendingCount = max(peakPendingCount, pending)
            return true
        }
    }

    /// Promotes a reservation before committing so shutdown cannot release owners between
    /// admission and GPU submission. The commit runs outside the tracker lock. If it fails, retire
    /// the ticket here; there will be no Metal completion callback to release it.
    func submit(_ ticket: Ticket, committing operation: () throws -> Void) throws -> Bool {
        guard beginCommit(ticket) else { return false }
        do {
            try operation()
        } catch {
            failCommit(ticket)
            throw error
        }
        return finishCommit(ticket)
    }

    private func beginCommit(_ ticket: Ticket) -> Bool {
        guard ticket.owner === owner else {
            lock.withLock { increment(&rejectedCount) }
            return false
        }
        return lock.withLock {
            guard !closed, case .reserved(ticket.serial) = slots[ticket.slot] else {
                increment(&rejectedCount)
                return false
            }
            completionGroup.enter()
            slots[ticket.slot] = .committing(ticket.serial)
            let pending = slots.reduce(into: 0) { count, slot in
                if case .committing = slot { count += 1 }
                if case .submitted = slot { count += 1 }
            }
            peakPendingCount = max(peakPendingCount, pending)
            return true
        }
    }

    private func finishCommit(_ ticket: Ticket) -> Bool {
        lock.withLock {
            guard case .committing(ticket.serial) = slots[ticket.slot] else { return false }
            slots[ticket.slot] = .submitted(ticket.serial)
            increment(&submittedCount)
            return true
        }
    }

    private func failCommit(_ ticket: Ticket) {
        guard ticket.owner === owner else { return }
        let retired = lock.withLock { () -> Bool in
            guard case .committing(ticket.serial) = slots[ticket.slot] else { return false }
            slots[ticket.slot] = .free
            increment(&failedCommitCount)
            return true
        }
        if retired { completionGroup.leave() }
    }

    func complete(_ ticket: Ticket) {
        guard ticket.owner === owner else { return }
        let retired = lock.withLock { () -> Bool in
            guard case .submitted(ticket.serial) = slots[ticket.slot] else { return false }
            slots[ticket.slot] = .free
            increment(&retiredCount)
            return true
        }
        if retired { completionGroup.leave() }
    }

    /// A failed command makes the current session terminal. Close admission
    /// under the ticket lock, report the fault, then finish retiring the ticket.
    /// Other submitted commands retain their slots until their own completions.
    /// A stale, duplicate, or foreign callback cannot close a healthy session.
    @discardableResult
    func failGPUCompletion(_ ticket: Ticket) -> Bool {
        guard ticket.owner === owner else { return false }
        let failure = lock.withLock { () -> (first: Bool, observer: DispatchGroup?)? in
            guard case .submitted(ticket.serial) = slots[ticket.slot] else { return nil }
            slots[ticket.slot] = .reportingFailure
            increment(&failedGPUCompletionCount)
            return (failedGPUCompletionCount == 1, closeLocked())
        }
        guard let failure else { return false }
        // Both polling and asynchronous teardown must see a pending ticket
        // until the runtime has recorded the fault. Do not nest host locks.
        if failure.first { containGPUFailure() }
        lock.withLock {
            slots[ticket.slot] = .free
            increment(&retiredCount)
        }
        completionGroup.leave()
        notifyRetirement(failure.observer)
        return true
    }

    /// Cancels pending reservations. Commit-in-progress and committed work retains its accounting
    /// until the commit fails or Metal completes the command.
    func close() {
        let groupToNotify = lock.withLock { closeLocked() }
        notifyRetirement(groupToNotify)
    }

    private func closeLocked() -> DispatchGroup? {
        guard !closed else { return nil }
        closed = true
        for index in slots.indices {
            if case .reserved = slots[index] { slots[index] = .free }
        }
        guard !completionObserverRegistered else { return nil }
        completionObserverRegistered = true
        completionObserverRegistrationCount += 1
        return completionGroup
    }

    private func notifyRetirement(_ group: DispatchGroup?) {
        group?.notify(queue: .global(qos: .utility)) { [signal = retirementSignal] in
            signal.complete()
        }
    }

    var isClosed: Bool { lock.withLock { closed } }

    /// This session has observed a terminal Metal command-buffer error.
    var hasGPUFailure: Bool { lock.withLock { failedGPUCompletionCount != 0 } }

    var pending: Int {
        metrics.pendingCount
    }

    /// Retirement is possible even after admission has closed.
    var canReplaceTargetGeneration: Bool { !metrics.hasGenerationOwners }

    /// Check admission and retirement together. A failed completion can close
    /// the tracker and retire its final ticket between two separate queries.
    var canAdmitTargetReplacement: Bool {
        let current = metrics
        return !current.isClosed && !current.hasGenerationOwners
    }

    var metrics: NativeFrameSubmissionMetrics {
        lock.withLock {
            var reserved = 0
            var pending = 0
            for slot in slots {
                switch slot {
                case .free: break
                case .reserved: reserved += 1
                case .committing, .submitted, .reportingFailure: pending += 1
            }
            }
            return NativeFrameSubmissionMetrics(isClosed: closed, reservedCount: reserved,
                                                pendingCount: pending, submittedCount: submittedCount,
                                                retiredCount: retiredCount, failedCommitCount: failedCommitCount,
                                                rejectedCount: rejectedCount,
                                                peakPendingCount: peakPendingCount)
        }
    }

    /// Only confirmed retirement permits release. Cancellation, timeout and excess
    /// callers leave the session closed and its outstanding work owned for a retry.
    func waitForRetirement(timeout: TimeInterval) async -> Bool {
        await retirementResult(timeout: timeout) == .completed
    }

    func retirementResult(timeout: TimeInterval) async -> EngineRetirementSignal.WaitResult? {
        guard lock.withLock({ closed }) else { return nil }
        return await retirementSignal.wait(timeout: timeout)
    }

    var pendingRetirementWaiterCount: Int { retirementSignal.pendingWaiterCount }

    var retirementObserverRegistrationCount: Int {
        lock.withLock { completionObserverRegistrationCount }
    }

    private func increment(_ value: inout UInt64) {
        if value < UInt64.max { value += 1 }
    }
}
