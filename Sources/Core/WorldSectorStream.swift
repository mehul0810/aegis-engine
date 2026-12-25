import Foundation

public enum WorldSectorStreamError: Error, Equatable, Sendable {
    case stopped
}

/// Asynchronously loads game-selected sectors. Order desired requests by priority.
/// Requests identify a content generation as well as a sector. Keep the currently visible
/// generation in the requested set while staging its replacement; both generations count
/// against the same sector and byte limits until the caller commits the new one.
///
/// An optional shared budget reserves each request's declared resident bytes as both
/// logical and estimated staging bytes before submission. Validated results move to resident
/// until eviction. External copies, loader scratch and GPU allocations need separate accounting.
/// Budget rejection is reported by loadError. Retry with retryFailedLoads after freeing capacity.
///
/// When renderer, collision, and walkability content must switch together, use a complete
/// `WorldSectorGeneration` as the payload and validate it against the request before admission.
/// The generic initializer defaults to accepting payloads for source compatibility; use
/// `WorldSectorGeneration.makeValidatedStream` to require manifest/request identity checks.
public actor WorldSectorStream<ID: Hashable & Sendable, Payload: Sendable> {
    public typealias Request = WorldSectorWindow<ID, Payload>.Request

    public typealias Load = @Sendable (Request) async throws -> Payload
    public typealias Validate = @Sendable (Request, Payload) -> Bool
    private typealias Retirement = @Sendable (Result<Void, any Error>) async -> Void
    private typealias Submit = @Sendable (
        Request, SectorCompletionState<Payload>, @escaping Retirement
    ) throws -> EngineJobHandle<Void>

    public enum Failure: Error, Equatable {
        case payloadDoesNotMatchRequest
    }

    public struct Usage: Equatable, Sendable {
        public let residentCount: Int
        public let residentBytes: Int
        public let loadingCount: Int
        public let loadingBytes: Int
        /// Generations awaiting queue capacity or a renewed optional grant. These hold no new lease.
        public let deferredCount: Int
    }

    private struct Key: Hashable, Sendable {
        let id: ID
        let generationID: UInt64
    }

    private struct Job: Sendable {
        let request: Request
        let handle: EngineJobHandle<Void>
        let completion: Task<Void, Never>
        let lease: ResourceResidencyLease?
        var obsolete = false

        func cancel(in budget: ResourceResidencyBudget?) {
            if let lease { _ = budget?.cancel(lease) }
            handle.cancel()
        }
    }

    private var window: WorldSectorWindow<ID, Payload>
    private let maximumLoads: Int
    private let maximumResidentBytes: Int
    private let submit: Submit
    private let ownedJobSystem: EngineJobSystem?
    private let runtimeOwner: EngineRuntime?
    private let validate: Validate
    private let residencyBudget: ResourceResidencyBudget?
    private var residentLeases: [Key: ResourceResidencyLease] = [:]
    private var isStopped = false
    private var requested: [Request] = []
    // A completion can schedule required work, but cannot renew an optional grant.
    private var automaticCount = 0
    private var requestedByKey: [Key: Request] = [:]
    private var requestedGenerationsByID: [ID: Set<UInt64>] = [:]
    private var jobs: [Key: Job] = [:]
    private var reservedBytes = 0
    private var failures: [Key: (request: Request, error: any Error)] = [:]
    private var deferred: [Key: Request] = [:]

    public init?(maximumSectors: Int, maximumSectorBytes: Int, maximumResidentBytes: Int,
                 maximumConcurrentLoads: Int, jobSystem: EngineJobSystem? = nil,
                 validate: @escaping Validate = { _, _ in true },
                 load: @escaping Load) {
        self.init(maximumSectors: maximumSectors, maximumSectorBytes: maximumSectorBytes,
                  maximumResidentBytes: maximumResidentBytes, maximumConcurrentLoads: maximumConcurrentLoads,
                  jobSystem: jobSystem, residencyBudget: nil, validate: validate, load: load)
    }

    public init?(maximumSectors: Int, maximumSectorBytes: Int, maximumResidentBytes: Int,
                 maximumConcurrentLoads: Int, jobSystem: EngineJobSystem? = nil,
                 residencyBudget: ResourceResidencyBudget?,
                 validate: @escaping Validate = { _, _ in true },
                 load: @escaping Load) {
        guard maximumConcurrentLoads > 0, maximumConcurrentLoads <= maximumSectors,
              maximumSectors <= EngineJobSystemConfiguration.maximumPendingQueueLimit,
              let window = WorldSectorWindow<ID, Payload>(maximumSectors: maximumSectors,
                                                          maximumSectorBytes: maximumSectorBytes,
                                                          maximumResidentBytes: maximumResidentBytes) else { return nil }
        let scheduler: EngineJobSystem
        if let jobSystem {
            scheduler = jobSystem
        } else {
            guard let configuration = EngineJobSystemConfiguration.recommended(
                maximumConcurrentJobs: maximumConcurrentLoads, maximumQueuedJobs: maximumSectors,
                maximumOutstandingMemoryBytes: maximumResidentBytes
            ) else { return nil }
            scheduler = EngineJobSystem(configuration: configuration)
        }
        self.window = window
        maximumLoads = maximumConcurrentLoads
        self.maximumResidentBytes = maximumResidentBytes
        submit = { request, state, didRetire in
            try scheduler.submit(qos: .utility, estimatedMemoryBytes: request.residentBytes, operation: {
                try Task.checkCancellation()
                state.store(try await load(request))
            }, onCompletion: { _ in state.noteCompletionCallback() }, didRetire: didRetire)
        }
        ownedJobSystem = jobSystem == nil ? scheduler : nil
        runtimeOwner = nil
        self.validate = validate
        self.residencyBudget = residencyBudget
    }

    /// Creates a stream whose load jobs are admitted and canceled by the owning runtime.
    public init?(maximumSectors: Int, maximumSectorBytes: Int, maximumResidentBytes: Int,
                 maximumConcurrentLoads: Int, runtime: EngineRuntime,
                 validate: @escaping Validate = { _, _ in true },
                 load: @escaping Load) {
        self.init(maximumSectors: maximumSectors, maximumSectorBytes: maximumSectorBytes,
                  maximumResidentBytes: maximumResidentBytes, maximumConcurrentLoads: maximumConcurrentLoads,
                  runtime: runtime, residencyBudget: nil, validate: validate, load: load)
    }

    public init?(maximumSectors: Int, maximumSectorBytes: Int, maximumResidentBytes: Int,
                 maximumConcurrentLoads: Int, runtime: EngineRuntime,
                 residencyBudget: ResourceResidencyBudget?,
                 validate: @escaping Validate = { _, _ in true },
                 load: @escaping Load) {
        guard maximumConcurrentLoads > 0, maximumConcurrentLoads <= maximumSectors,
              maximumSectors <= EngineJobSystemConfiguration.maximumPendingQueueLimit,
              runtime.jobMetrics != nil,
              let window = WorldSectorWindow<ID, Payload>(maximumSectors: maximumSectors,
                                                         maximumSectorBytes: maximumSectorBytes,
                                                         maximumResidentBytes: maximumResidentBytes) else { return nil }
        self.window = window
        self.maximumLoads = maximumConcurrentLoads
        self.maximumResidentBytes = maximumResidentBytes
        submit = { request, state, didRetire in
            try runtime.submitJob(qos: .utility, estimatedMemoryBytes: request.residentBytes, operation: {
                try Task.checkCancellation()
                state.store(try await load(request))
            }, onCompletion: { _ in state.noteCompletionCallback() }, didRetire: didRetire)
        }
        ownedJobSystem = nil
        runtimeOwner = runtime
        self.validate = validate
        self.residencyBudget = residencyBudget
    }

    deinit {
        for job in jobs.values { job.cancel(in: residencyBudget) }
        if let ownedJobSystem {
            Task { await ownedJobSystem.shutdown() }
        }
    }

    public var usage: Usage {
        Usage(residentCount: window.residentCount, residentBytes: window.residentBytes,
              loadingCount: jobs.count, loadingBytes: reservedBytes, deferredCount: deferred.count)
    }

    /// Returns the payload only when exactly one generation for `id` is currently requested.
    /// Use the generation-specific overload while staging old and new generations together.
    public func payload(for id: ID) -> Payload? {
        guard let request = uniqueRequestedRequest(for: id) else { return nil }
        return payload(for: request)
    }

    public func payload(for id: ID, generationID: UInt64) -> Payload? {
        window.payload(for: id, generationID: generationID)
    }

    public func payload(for request: Request) -> Payload? {
        window.payload(for: request)
    }

    public func localOrigin(for id: ID, relativeTo origin: WorldPosition,
                            maximumAxisOffsetMeters: Double) -> SIMD3<Float>? {
        guard let request = uniqueRequestedRequest(for: id) else { return nil }
        return localOrigin(for: request, relativeTo: origin,
                           maximumAxisOffsetMeters: maximumAxisOffsetMeters)
    }

    public func localOrigin(for id: ID, generationID: UInt64, relativeTo origin: WorldPosition,
                            maximumAxisOffsetMeters: Double) -> SIMD3<Float>? {
        window.localOrigin(for: id, generationID: generationID, relativeTo: origin,
                           maximumAxisOffsetMeters: maximumAxisOffsetMeters)
    }

    public func localOrigin(for request: Request, relativeTo origin: WorldPosition,
                            maximumAxisOffsetMeters: Double) -> SIMD3<Float>? {
        window.localOrigin(for: request, relativeTo: origin,
                           maximumAxisOffsetMeters: maximumAxisOffsetMeters)
    }

    /// The error from the last attempt for a currently requested generation.
    public func loadError(for id: ID) -> (any Error)? {
        guard let request = uniqueRequestedRequest(for: id) else { return nil }
        return loadError(for: request)
    }

    public func loadError(for request: Request) -> (any Error)? {
        guard let failure = failures[Key(id: request.id, generationID: request.generationID)],
              failure.request == request else { return nil }
        return failure.error
    }

    /// Exact generation state immediately before the actor installs a required window.
    /// A resident payload has passed validation. An in-flight load can still fail.
    public enum PriorLoad: Equatable, Sendable {
        case absent, waiting, deferred, loading, resident, failed
    }

    /// Promote a window to required service and return prior states in request order.
    /// No completion can interleave observation and promotion. A retry clears only
    /// the named failure when its full request is retained in this window.
    public func updateRequired(_ requests: [Request], retryingFailureOf retry: Request? = nil) throws -> [PriorLoad] {
        guard !isStopped else { throw WorldSectorStreamError.stopped }
        guard requests.count <= window.maximumSectors else {
            throw WorldSectorWindow<ID, Payload>.Rejection.tooManySectors
        }
        let previous = requests.map { request -> PriorLoad in
            let key = Key(id: request.id, generationID: request.generationID)
            guard requestedByKey[key] == request else { return .absent }
            if window.contains(request.id, generationID: request.generationID) { return .resident }
            if let job = jobs[key], !job.obsolete, job.request == request { return .loading }
            if failures[key]?.request == request { return .failed }
            return deferred[key] == request ? .deferred : .waiting
        }
        try install(requests, automaticCount: requests.count, retryFailedLoads: false, retry: retry) { false }
        return previous
    }

    /// Validates the whole request before changing the resident set or canceling any jobs.
    /// To replace a visible generation, request both old and new manifests until the new payload
    /// is ready, then update to the new generation alone. The overlap consumes normal window
    /// capacity and byte budget. A configured payload validator rejects stale or mis-keyed loader results.
    /// An obsolete job keeps its reservation until the supplied loader actually returns.
    public func update(_ requested: [Request], retryFailedLoads: Bool = false) throws {
        try install(requested, automaticCount: requested.count, retryFailedLoads: retryFailedLoads) { false }
    }

    private func install(_ requested: [Request], automaticCount: Int, retryFailedLoads: Bool,
                         retry: Request? = nil, canStartOptional: () -> Bool) throws {
        guard !isStopped else { throw WorldSectorStreamError.stopped }
        if let runtimeOwner {
            try applyRuntimeUpdate(requested, retryFailedLoads: retryFailedLoads, runtime: runtimeOwner)
        } else {
            try applyUpdate(requested, retryFailedLoads: retryFailedLoads)
        }
        // The displaced window must have dropped its payloads before reusing any charge.
        releaseEvictedLeases()
        deferred = deferred.filter { requestedByKey[$0.key] == $0.value }
        for (key, job) in jobs where !job.obsolete && requestedByKey[key] != job.request {
            jobs[key]?.obsolete = true
            job.cancel(in: residencyBudget)
        }
        // Window validation and the runtime gate must succeed before any retry.
        if let retry {
            let key = Key(id: retry.id, generationID: retry.generationID)
            if failures[key]?.request == retry { failures.removeValue(forKey: key) }
        }
        self.automaticCount = automaticCount
        schedule(canStartOptional: canStartOptional)
        for request in requested.dropFirst(automaticCount) {
            let key = Key(id: request.id, generationID: request.generationID)
            if !window.contains(request.id, generationID: request.generationID),
               jobs[key]?.obsolete != false, failures[key] == nil {
                deferred[key] = request
            }
        }
    }

    /// List optional generations in descending priority. Admission scans forward and
    /// trimming scans backward, skipping items too large for the remaining allowance.
    /// Both lists together must be a valid window even under pressure.
    /// Supply a fresh decision for each update. The returned target is not a load receipt.
    /// Resubmit the desired lists after recovery to restore deferred generations.
    @discardableResult
    public func update(required: [Request], optional: [Request], pressure: ResourcePressurePolicy.Decision,
                       retryFailedLoads: Bool = false) throws -> [Request] {
        let target = try select(required: required, optional: optional, pressure: pressure)
        try update(target, retryFailedLoads: retryFailedLoads)
        return target
    }

    private func select(required: [Request], optional: [Request],
                        pressure: ResourcePressurePolicy.Decision) throws -> [Request] {
        guard !isStopped else { throw WorldSectorStreamError.stopped }
        guard required.count <= window.maximumSectors,
              optional.count <= window.maximumSectors - required.count else {
            throw WorldSectorWindow<ID, Payload>.Rejection.tooManySectors
        }
        try window.validateRequests(required + optional)

        // Select whole resident generations from the lowest priority end, without
        // exceeding the requested reduction or borrowing unused staging capacity.
        var trimmed = Set<Int>()
        if case let .request(limit) = pressure.residencyReduction {
            var remaining = limit
            for index in optional.indices.reversed() {
                let request = optional[index]
                guard UInt64(request.residentBytes) <= remaining,
                      window.contains(request.id, generationID: request.generationID) else { continue }
                trimmed.insert(index)
                remaining -= UInt64(request.residentBytes)
                if remaining == 0 { break }
            }
        }

        var target = required
        var allowance: UInt64 = 0
        if case let .allow(limit) = pressure.optionalAdmission { allowance = limit }
        for (index, request) in optional.enumerated() where !trimmed.contains(index) {
            let key = Key(id: request.id, generationID: request.generationID)
            if window.contains(request.id, generationID: request.generationID) {
                target.append(request)
            } else if let job = jobs[key], !job.obsolete, job.request == request {
                // Already reserved work consumes no new headroom. Cancel it only on
                // observed pressure, never just because its own charge filled the budget.
                if pressure.observedPriority == .normal { target.append(request) }
            } else if UInt64(request.residentBytes) <= allowance {
                allowance -= UInt64(request.residentBytes)
                target.append(request)
            }
        }
        return target
    }

    /// Apply the latest coordinated grant once, on this actor after any queue delay.
    /// Supply the coordinator's monotonic nanosecond clock. The clock must not block.
    /// The consumer serializes updates and owns the required/optional split.
    /// The target includes selections awaiting a slot. Resubmit with a fresh grant
    /// for deferred optional loads. Required loads still schedule automatically.
    @discardableResult
    public func update(required: [Request], optional: [Request],
                       decision: OptionalWorkOrchestrator.Coordinator.Decision,
                       now: @Sendable () -> UInt64, retryFailedLoads: Bool = false) throws -> [Request] {
        let target = try select(required: required, optional: optional, pressure: decision.streamingPressure(at: now()))
        try install(target, automaticCount: required.count, retryFailedLoads: retryFailedLoads) {
            if case .allow = decision.streamingPressure(at: now()).optionalAdmission { return true }
            return false
        }
        return target
    }

    /// Apply a pressure decision at the point of use. Expired or future-dated
    /// readings cannot admit new optional generations. Expired observed pressure
    /// may still request a safe reduction. Required generations and already
    /// reserved work retain their existing ownership semantics.
    @discardableResult
    public func update(required: [Request], optional: [Request], pressure: ResourcePressurePolicy.Decision,
                       atMonotonicTimeNanoseconds now: UInt64, maximumSampleAgeNanoseconds: UInt64,
                       retryFailedLoads: Bool = false) throws -> [Request] {
        try update(required: required, optional: optional,
                   pressure: pressure.rejectingStaleTelemetry(at: now, maximumAgeNanoseconds: maximumSampleAgeNanoseconds),
                   retryFailedLoads: retryFailedLoads)
    }

    private func applyRuntimeUpdate(_ requested: [Request], retryFailedLoads: Bool,
                                    runtime: EngineRuntime) throws {
        // Build the replacement state outside the runtime gate. IDs are caller-defined Hashable
        // values, and retiring a payload can run its deinitializer; neither may run under a lock
        // that stopAdmission must acquire.
        var nextWindow = window
        try nextWindow.retainRequested(requested)
        let wanted = Dictionary(uniqueKeysWithValues: requested.map {
            (Key(id: $0.id, generationID: $0.generationID), $0)
        })
        var generationsByID: [ID: Set<UInt64>] = [:]
        for request in requested {
            generationsByID[request.id, default: []].insert(request.generationID)
        }
        let nextFailures = retryFailedLoads
            ? [:]
            : failures.filter { wanted[$0.key] == $0.value.request }

        let displacedWindow = window
        let displacedRequested = self.requested
        let displacedByKey = requestedByKey
        let displacedGenerationsByID = requestedGenerationsByID
        let displacedFailures = failures
        let wasRunning = runtime.withRunningSession {
            self.window = nextWindow
            self.requested = requested
            self.requestedByKey = wanted
            self.requestedGenerationsByID = generationsByID
            self.failures = nextFailures
        }
        withExtendedLifetime((displacedWindow, displacedRequested, displacedByKey,
                              displacedGenerationsByID, displacedFailures)) {}
        guard wasRunning else {
            stopForRuntimeShutdown()
            throw WorldSectorStreamError.stopped
        }
    }

    private func releaseEvictedLeases() {
        guard let residencyBudget else { return }
        for key in residentLeases.keys.filter({ requestedByKey[$0] == nil }) {
            if let lease = residentLeases.removeValue(forKey: key) {
                _ = residencyBudget.release(lease)
            }
        }
    }

    private func applyUpdate(_ requested: [Request], retryFailedLoads: Bool) throws {
        try window.retainRequested(requested)
        let wanted = Dictionary(uniqueKeysWithValues: requested.map {
            (Key(id: $0.id, generationID: $0.generationID), $0)
        })
        var generationsByID: [ID: Set<UInt64>] = [:]
        for request in requested {
            generationsByID[request.id, default: []].insert(request.generationID)
        }
        self.requested = requested
        requestedByKey = wanted
        requestedGenerationsByID = generationsByID
        if retryFailedLoads {
            failures.removeAll(keepingCapacity: true)
        } else {
            failures = failures.filter { wanted[$0.key] == $0.value.request }
        }
    }

    /// For deterministic checks or shutdown. Call after the final update; this waits
    /// for remaining loader calls to return, including canceled work. Queue-deferred
    /// requests have no running job. Resubmit the desired window to retry them.
    public func waitForLoads() async {
        while let task = jobs.values.first?.completion {
            await task.value
        }
    }

    private func uniqueRequestedRequest(for id: ID) -> Request? {
        guard let generationIDs = requestedGenerationsByID[id], generationIDs.count == 1,
              let generationID = generationIDs.first else { return nil }
        return requestedByKey[Key(id: id, generationID: generationID)]
    }

    private func estimate(for request: Request) -> ResourceResidencyEstimate {
        // retainRequested validated the positive cost before any reservation.
        ResourceResidencyEstimate(logicalByteCount: request.residentBytes,
                                  estimatedByteCount: request.residentBytes)!
    }

    private func schedule(canStartOptional: () -> Bool = { false }) {
        for (index, request) in requested.enumerated() {
            let key = Key(id: request.id, generationID: request.generationID)
            guard jobs.count < maximumLoads else { return }
            guard !window.contains(request.id, generationID: request.generationID),
                  jobs[key] == nil, failures[key] == nil else { continue }
            let remaining = maximumResidentBytes - window.residentBytes - reservedBytes
            // Canceled jobs retain their charge until retirement. Keep scanning
            // in priority order for smaller requests that fit in the meantime.
            guard request.residentBytes <= remaining else { continue }
            guard index < automaticCount || canStartOptional() else { return }
            let lease: ResourceResidencyLease?
            do {
                lease = try residencyBudget?.admit(estimate(for: request), to: .staging)
            } catch {
                deferred.removeValue(forKey: key)
                failures[key] = (request, error)
                continue
            }
            do {
                let state = SectorCompletionState<Payload>()
                let retirement = SectorRetirementLatch()
                // Jobs return Void. Only the stream takes ownership of the staged value.
                // A retained job handle must not pin a rejected or evicted payload.
                let handle = try submit(request, state, { [weak self, lease, residencyBudget] result in
                    if state.markHandled() {
                        if let self {
                            await self.finish(key, request: request, state: state, result: result)
                        } else {
                            // The stream vanished while the loader was running.
                            _ = state.take()
                            if let lease { _ = residencyBudget?.release(lease) }
                        }
                    }
                    await retirement.complete()
                })
                let completion = Task.detached(priority: .utility) { [weak self] in
                    let result: Result<Void, any Error>
                    do { result = .success(try await handle.value()) }
                    catch { result = .failure(error) }
                    if state.hasCompletionCallback {
                        await retirement.wait()
                        return
                    }
                    // Queued jobs cancelled before execution skip the scheduler callbacks.
                    guard state.markHandled(), let self else { return }
                    await self.finish(key, request: request, state: state, result: result)
                }
                jobs[key] = Job(request: request, handle: handle, completion: completion, lease: lease)
                reservedBytes += request.residentBytes
                deferred.removeValue(forKey: key)
            } catch {
                if let lease { _ = residencyBudget?.release(lease) }
                if case EngineJobSystemError.queueFull = error {
                    // Preserve caller priority and make one failed submission per scheduling pass.
                    for waiting in requested[index...] {
                        let waitingKey = Key(id: waiting.id, generationID: waiting.generationID)
                        if !window.contains(waiting.id, generationID: waiting.generationID),
                           jobs[waitingKey] == nil, failures[waitingKey] == nil {
                            deferred[waitingKey] = waiting
                        }
                    }
                    return
                }
                deferred.removeValue(forKey: key)
                failures[key] = (request, error)
            }
        }
    }

    private func finish(_ key: Key, request: Request, state: SectorCompletionState<Payload>,
                        result: Result<Void, any Error>) {
        guard let job = jobs.removeValue(forKey: key) else { return }
        reservedBytes -= request.residentBytes
        // End the lifetime of any rejected payload before returning its reservation.
        let admitted = publish(key, job: job, payload: state.take(), result: result)
        if let lease = job.lease {
            if admitted { residentLeases[key] = lease }
            else { _ = residencyBudget?.release(lease) }
        }
        if !isStopped { schedule() }
    }

    private func publish(_ key: Key, job: Job, payload: Payload?, result: Result<Void, any Error>) -> Bool {
        let request = job.request
        var nextWindow = window
        var nextFailures = failures
        var admitted = false
        if !job.obsolete && !isStopped {
            do {
                try result.get()
                guard let payload, validate(request, payload) else { throw Failure.payloadDoesNotMatchRequest }
                if let lease = job.lease, let residencyBudget {
                    guard try residencyBudget.transition(lease, to: .resident, estimate: estimate(for: request)) else {
                        throw CancellationError()
                    }
                }
                nextWindow.admit(request, payload: payload)
                admitted = true
            } catch {
                nextFailures[key] = (request, error)
            }
        }

        if let runtimeOwner {
            let displacedWindow = window
            let displacedFailures = failures
            let accepted = runtimeOwner.withRunningSession {
                self.window = nextWindow
                self.failures = nextFailures
            }
            withExtendedLifetime((displacedWindow, displacedFailures)) {}
            guard accepted else {
                stopForRuntimeShutdown()
                return false
            }
        } else {
            window = nextWindow
            failures = nextFailures
        }
        return admitted
    }

    private func stopForRuntimeShutdown() {
        guard !isStopped else { return }
        isStopped = true
        requested.removeAll(keepingCapacity: false)
        requestedByKey.removeAll(keepingCapacity: false)
        requestedGenerationsByID.removeAll(keepingCapacity: false)
        failures.removeAll(keepingCapacity: false)
        deferred.removeAll(keepingCapacity: false)
        for (key, job) in Array(jobs) where !job.obsolete {
            jobs[key]?.obsolete = true
            job.cancel(in: residencyBudget)
        }
    }
}

private final class SectorCompletionState<Payload: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var payload: Payload?
    private var handled = false
    private var completionCallbackRan = false

    func store(_ value: Payload) {
        lock.withLock { payload = .some(value) }
    }

    func take() -> Payload? {
        lock.withLock {
            defer { payload = nil }
            return payload
        }
    }

    var hasCompletionCallback: Bool {
        lock.lock()
        defer { lock.unlock() }
        return completionCallbackRan
    }

    func noteCompletionCallback() {
        lock.lock()
        completionCallbackRan = true
        lock.unlock()
    }

    func markHandled() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !handled else { return false }
        handled = true
        return true
    }
}

private actor SectorRetirementLatch {
    private var completed = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !completed else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func complete() {
        guard !completed else { return }
        completed = true
        let pending = waiters
        waiters.removeAll(keepingCapacity: false)
        for waiter in pending { waiter.resume() }
    }
}
