/// Optional, explicitly enabled, memory-only diagnostic summaries. The
/// default engine diagnostics are independent of this queue. No automatic
/// sampling, files, networking, wall-clock time or machine identifiers.
///
/// Serialize calls on one owner outside real-time rendering or audio
/// callbacks. The class is intentionally not Sendable; references share one
/// queue rather than copy its state. Withdrawal clears that owned queue,
/// not caller-owned snapshot copies.
public final class LocalTelemetryQueue {
    public enum LatencyBand: String, Equatable, Encodable, Sendable {
        case under16Point7MS, under33Point4MS, under50MS, under100MS, atLeast100MS

        fileprivate init(milliseconds: Double) {
            switch milliseconds {
            case ..<16.7: self = .under16Point7MS
            case ..<33.4: self = .under33Point4MS
            case ..<50: self = .under50MS
            case ..<100: self = .under100MS
            default: self = .atLeast100MS
            }
        }
    }

    public enum CountBand: String, Equatable, Encodable, Sendable {
        case none, oneToSeven, eightTo31, thirtyTwoTo127, atLeast128

        fileprivate init(count: UInt64) {
            switch count {
            case 0: self = .none
            case 1...7: self = .oneToSeven
            case 8...31: self = .eightTo31
            case 32...127: self = .thirtyTwoTo127
            default: self = .atLeast128
            }
        }
    }

    public enum MissBand: String, Equatable, Encodable, Sendable {
        case none, under10Percent, under25Percent, under50Percent, atLeast50Percent

        fileprivate init(ratio: Double) {
            switch ratio {
            case 0: self = .none
            case ..<0.1: self = .under10Percent
            case ..<0.25: self = .under25Percent
            case ..<0.5: self = .under50Percent
            default: self = .atLeast50Percent
            }
        }
    }

    public enum Fault: String, Equatable, Encodable, Sendable {
        case lifecycleRejected, resourceRefused, dependencyFailed, internalContract, gpuOperationFailed
    }

    public struct FrameSummary: Equatable, Encodable, Sendable {
        public let sampleCount: CountBand
        public let p95: LatencyBand
        public let misses: MissBand

        fileprivate init(_ stats: FrameStatistics) {
            sampleCount = CountBand(count: UInt64(stats.count))
            p95 = LatencyBand(milliseconds: stats.p95Milliseconds)
            misses = MissBand(ratio: Double(stats.overBudget) / Double(stats.count))
        }
    }

    public struct JobSummary: Equatable, Encodable, Sendable {
        public let queued: CountBand
        public let running: CountBand
        public let failures: CountBand
        public let refusals: CountBand

        fileprivate init?(_ metrics: EngineJobSystemMetrics) {
            guard let queued = UInt64(exactly: metrics.queuedJobCount),
                  let running = UInt64(exactly: metrics.runningJobCount) else { return nil }
            self.queued = CountBand(count: queued)
            self.running = CountBand(count: running)
            failures = CountBand(count: metrics.failedCount)
            refusals = CountBand(count: metrics.rejectedCount)
        }
    }

    /// Closed schema only. No arbitrarily named fields, user/session/content
    /// IDs, path strings, stack traces, exact times, raw hardware descriptors,
    /// or dynamic error descriptions can be inserted.
    public enum Record: Equatable, Encodable, Sendable {
        case frames(FrameSummary)
        case jobs(JobSummary)
        case fault(Fault)
    }

    public struct Snapshot: Equatable, Encodable, Sendable {
        public let schemaVersion: Int
        public let records: [Record]

        fileprivate init(records: [Record]) {
            schemaVersion = 1
            self.records = records
        }
    }

    fileprivate final class ConsentIdentity: Sendable {}

    /// Opaque in-memory authorization for a single explicit recording period.
    /// Not an account, session identifier, preference, or persistent consent.
    public struct Consent: Sendable {
        fileprivate let identity: ConsentIdentity
    }

    public enum Admission: Equatable, Sendable {
        case recorded, recordedEvictingOldest, disabledOrStaleConsent, invalidInputOrClock
    }

    private struct Timed {
        let recordedAt: UInt64
        let record: Record
    }

    public let maximumRecords: Int
    public let retentionSeconds: UInt64
    private var identity: ConsentIdentity?
    private var storage: [Timed?] = []
    private var head = 0
    private var count = 0
    private var lastTime: UInt64 = 0

    public init?(maximumRecords: Int, retentionSeconds: UInt64) {
        guard (1...1024).contains(maximumRecords), (1...86_400).contains(retentionSeconds)
        else { return nil }
        self.maximumRecords = maximumRecords
        self.retentionSeconds = retentionSeconds
    }

    /// The consumer calls this only after its own affirmative local opt-in.
    /// No implicit opt-in on init, refresh, read, or construction of a report.
    public func beginLocalRecording(monotonicSeconds: UInt64) -> Consent? {
        guard identity == nil else { return nil }
        let id = ConsentIdentity()
        identity = id
        storage = Array(repeating: nil, count: maximumRecords)
        head = 0
        count = 0
        lastTime = monotonicSeconds
        return Consent(identity: id)
    }

    private func authorized(_ consent: Consent) -> Bool { identity === consent.identity }

    /// Consent withdrawal destroys all queue references and invalidates the
    /// old token immediately. In-memory ownership release is not a secure
    /// erase of allocator bytes nor of any previously copied snapshots.
    @discardableResult
    public func withdraw(_ consent: Consent) -> Bool {
        guard authorized(consent) else { return false }
        identity = nil
        storage = []
        head = 0
        count = 0
        lastTime = 0
        return true
    }

    /// Age is local elapsed time only. Never publish the supplied time.
    /// The owner must tick while recording or withdraw when suspending;
    /// no timer, clock observation or background task is installed.
    @discardableResult
    public func expire(consent: Consent, monotonicSeconds: UInt64) -> Bool {
        guard authorized(consent), monotonicSeconds >= lastTime else { return false }
        lastTime = monotonicSeconds
        while count > 0, let oldest = storage[head],
              monotonicSeconds - oldest.recordedAt >= retentionSeconds {
            storage[head] = nil
            head = (head + 1) % maximumRecords
            count -= 1
        }
        return true
    }

    private func append(_ record: Record, consent: Consent, monotonicSeconds: UInt64) -> Admission {
        guard authorized(consent) else { return .disabledOrStaleConsent }
        guard expire(consent: consent, monotonicSeconds: monotonicSeconds) else { return .invalidInputOrClock }
        let full = count == maximumRecords
        if full {
            storage[head] = nil
            head = (head + 1) % maximumRecords
            count -= 1
        }
        storage[(head + count) % maximumRecords] = Timed(recordedAt: monotonicSeconds, record: record)
        count += 1
        return full ? .recordedEvictingOldest : .recorded
    }

    /// Reuse the already computed frame statistics; never retain the input
    /// frame trace. Aggregate metrics are coarsened before queue admission.
    public func recordFrames(_ stats: FrameStatistics, consent: Consent,
                             monotonicSeconds: UInt64) -> Admission {
        guard authorized(consent) else { return .disabledOrStaleConsent }
        guard stats.count > 0, (0...stats.count).contains(stats.overBudget),
              stats.p95Milliseconds.isFinite, stats.p95Milliseconds >= 0 else { return .invalidInputOrClock }
        return append(.frames(FrameSummary(stats)), consent: consent, monotonicSeconds: monotonicSeconds)
    }

    /// Existing scheduler metrics may include precise timings and memory.
    /// The minimized schema intentionally excludes those fields.
    public func recordJobs(_ metrics: EngineJobSystemMetrics, consent: Consent,
                           monotonicSeconds: UInt64) -> Admission {
        guard authorized(consent) else { return .disabledOrStaleConsent }
        guard let summary = JobSummary(metrics) else { return .invalidInputOrClock }
        return append(.jobs(summary), consent: consent, monotonicSeconds: monotonicSeconds)
    }

    public func recordFault(_ fault: Fault, consent: Consent, monotonicSeconds: UInt64) -> Admission {
        append(.fault(fault), consent: consent, monotonicSeconds: monotonicSeconds)
    }

    /// Explicitly discard associated identifiers, counts and error details.
    public func recordRuntimeFault(_ error: EngineRuntimeError, consent: Consent,
                                   monotonicSeconds: UInt64) -> Admission {
        let fault: Fault
        switch error {
        case .invalidState, .jobSystemUnavailable: fault = .lifecycleRejected
        case .ownedResourceLimitReached, .resourceIdentifierExhausted: fault = .resourceRefused
        case .clockConfigurationMismatch: fault = .internalContract
        }
        return recordFault(fault, consent: consent, monotonicSeconds: monotonicSeconds)
    }

    public func recordJobFault(_ error: EngineJobSystemError, consent: Consent,
                               monotonicSeconds: UInt64) -> Admission {
        let fault: Fault
        switch error {
        case .queueFull, .identifierExhausted, .tooManyDependencies, .tooManyWaiters, .memoryBudgetFull:
            fault = .resourceRefused
        case .alreadyShutDown: fault = .lifecycleRejected
        case .foreignDependency, .dependencyFailed: fault = .dependencyFailed
        case .resultTypeMismatch, .invalidMemoryEstimate: fault = .internalContract
        }
        return recordFault(fault, consent: consent, monotonicSeconds: monotonicSeconds)
    }

    /// Owner-initiated local review, oldest first, with expiration applied.
    /// Returned values contain only the minimized schema. No export or send
    /// action is provided; retention of any copy is the caller's responsibility.
    public func snapshot(consent: Consent, monotonicSeconds: UInt64) -> Snapshot? {
        guard expire(consent: consent, monotonicSeconds: monotonicSeconds) else { return nil }
        var records = [Record]()
        records.reserveCapacity(count)
        for i in 0..<count {
            guard let record = storage[(head + i) % maximumRecords]?.record else { return nil }
            records.append(record)
        }
        return Snapshot(records: records)
    }
}
