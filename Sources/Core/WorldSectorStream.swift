import Foundation

public enum WorldSectorStreamError: Error, Equatable, Sendable {
    case stopped
}

/// Asynchronously loads game-selected sectors. Order desired requests by priority.
/// Requests identify a content generation as well as a sector. Keep the currently visible
/// generation in the requested set while staging its replacement; both generations count
/// against the same sector and byte limits until the caller commits the new one.
///
/// When renderer, collision, and walkability content must switch together, use a complete
/// `WorldSectorGeneration` as the payload and validate it against the request before admission.
/// The generic initializer defaults to accepting payloads for source compatibility; use
/// `WorldSectorGeneration.makeValidatedStream` to require manifest/request identity checks.
public actor WorldSectorStream<ID: Hashable & Sendable, Payload: Sendable> {
    public typealias Request = WorldSectorWindow<ID, Payload>.Request

    public typealias Load = @Sendable (Request) async throws -> Payload
    public typealias Validate = @Sendable (Request, Payload) -> Bool
    private typealias Completion = @Sendable (Result<Payload, any Error>) async -> Void
    private typealias Retirement = @Sendable (Result<Payload, any Error>) async -> Void
    private typealias Submit = @Sendable (
        Request, SectorCompletionHandler<Payload>, @escaping Retirement
    ) throws -> EngineJobHandle<Payload>

    public enum Failure: Error, Equatable {
        case payloadDoesNotMatchRequest
    }

    public struct Usage: Equatable, Sendable {
        public let residentCount: Int
        public let residentBytes: Int
        public let loadingCount: Int
        public let loadingBytes: Int
    }

    private struct Key: Hashable, Sendable {
        let id: ID
        let generationID: UInt64
    }

    private struct Job: Sendable {
        let request: Request
        let handle: EngineJobHandle<Payload>
        let completion: Task<Void, Never>
        var obsolete = false
    }

    private var window: WorldSectorWindow<ID, Payload>
    private let maximumLoads: Int
    private let maximumResidentBytes: Int
    private let submit: Submit
    private let ownedJobSystem: EngineJobSystem?
    private let runtimeOwner: EngineRuntime?
    private let validate: Validate
    private var isStopped = false
    private var requested: [Request] = []
    private var requestedByKey: [Key: Request] = [:]
    private var requestedGenerationsByID: [ID: Set<UInt64>] = [:]
    private var jobs: [Key: Job] = [:]
    private var reservedBytes = 0
    private var failures: [Key: (request: Request, error: any Error)] = [:]

    public init?(maximumSectors: Int, maximumSectorBytes: Int, maximumResidentBytes: Int,
                 maximumConcurrentLoads: Int, jobSystem: EngineJobSystem? = nil,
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
        submit = { request, onCompletion, didRetire in
            try scheduler.submit(qos: .utility, estimatedMemoryBytes: request.residentBytes, operation: {
                try Task.checkCancellation()
                return try await load(request)
            }, onCompletion: onCompletion.operation, didRetire: didRetire)
        }
        ownedJobSystem = jobSystem == nil ? scheduler : nil
        runtimeOwner = nil
        self.validate = validate
    }

    /// Creates a stream whose load jobs are admitted and canceled by the owning runtime.
    public init?(maximumSectors: Int, maximumSectorBytes: Int, maximumResidentBytes: Int,
                 maximumConcurrentLoads: Int, runtime: EngineRuntime,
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
        submit = { request, onCompletion, didRetire in
            try runtime.submitJob(qos: .utility, estimatedMemoryBytes: request.residentBytes, operation: {
                try Task.checkCancellation()
                return try await load(request)
            }, onCompletion: onCompletion.operation, didRetire: didRetire)
        }
        ownedJobSystem = nil
        runtimeOwner = runtime
        self.validate = validate
    }

    deinit {
        for job in jobs.values { job.handle.cancel() }
        if let ownedJobSystem {
            Task { await ownedJobSystem.shutdown() }
        }
    }

    public var usage: Usage {
        Usage(residentCount: window.residentCount, residentBytes: window.residentBytes,
              loadingCount: jobs.count, loadingBytes: reservedBytes)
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
        window.payload(for: request.id, generationID: request.generationID)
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
        window.localOrigin(for: request.id, generationID: request.generationID,
                           relativeTo: origin, maximumAxisOffsetMeters: maximumAxisOffsetMeters)
    }

    /// The error from the last attempt for a currently requested generation.
    public func loadError(for id: ID) -> (any Error)? {
        guard let request = uniqueRequestedRequest(for: id) else { return nil }
        return loadError(for: request)
    }

    public func loadError(for request: Request) -> (any Error)? {
        failures[Key(id: request.id, generationID: request.generationID)]?.error
    }

    /// Validates the whole request before changing the resident set or canceling any jobs.
    /// To replace a visible generation, request both old and new manifests until the new payload
    /// is ready, then update to the new generation alone. The overlap consumes normal window
    /// capacity and byte budget. A configured payload validator rejects stale or mis-keyed loader results.
    /// An obsolete job keeps its reservation until the supplied loader actually returns.
    public func update(_ requested: [Request], retryFailedLoads: Bool = false) throws {
        guard !isStopped else { throw WorldSectorStreamError.stopped }
        guard let runtimeOwner else {
            try applyUpdate(requested, retryFailedLoads: retryFailedLoads)
            schedule()
            return
        }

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
        let wasRunning = runtimeOwner.withRunningSession {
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

        for (key, job) in jobs where !job.obsolete && wanted[key] != job.request {
            jobs[key]?.obsolete = true
            job.handle.cancel()
        }
        schedule()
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
        for (key, job) in jobs where !job.obsolete && wanted[key] != job.request {
            jobs[key]?.obsolete = true
            job.handle.cancel()
        }
    }

    /// For deterministic checks or shutdown. Call after the final update; this waits
    /// for remaining loader calls to return, including canceled work.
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

    private func schedule() {
        for request in requested {
            let key = Key(id: request.id, generationID: request.generationID)
            guard jobs.count < maximumLoads else { return }
            guard !window.contains(request.id, generationID: request.generationID),
                  jobs[key] == nil, failures[key] == nil else { continue }
            let remaining = maximumResidentBytes - window.residentBytes - reservedBytes
            guard request.residentBytes <= remaining else { return }
            do {
                let completionState = SectorCompletionState()
                let retirement = SectorRetirementLatch()
                let completionHandler = SectorCompletionHandler<Payload> { [completionState] _ in
                    completionState.noteCompletionCallback()
                }
                let handle = try submit(request, completionHandler, { [weak self, completionState, retirement] result in
                    if let self, completionState.markHandled() {
                        await self.finish(key, request: request, result: result)
                    }
                    await retirement.complete()
                })
                let completion = Task.detached(priority: .utility) { [weak self, completionState, retirement] in
                    let result: Result<Payload, any Error>
                    do { result = .success(try await handle.value()) }
                    catch { result = .failure(error) }
                    if completionState.hasCompletionCallback {
                        await retirement.wait()
                        return
                    }
                    guard completionState.markHandled(), let self else { return }
                    await self.finish(key, request: request, result: result)
                }
                jobs[key] = Job(request: request, handle: handle, completion: completion)
                reservedBytes += request.residentBytes
            } catch {
                failures[key] = (request, error)
            }
        }
    }

    private func finish(_ key: Key, request: Request, result: Result<Payload, any Error>) {
        guard let job = jobs.removeValue(forKey: key) else { return }
        reservedBytes -= request.residentBytes

        // Validation is caller code. Run it before entering the session gate, then re-check the
        // runtime under that gate immediately before publishing the result.
        let validatedResult: Result<Payload, any Error>
        switch result {
        case let .success(payload):
            validatedResult = validate(request, payload)
                ? .success(payload)
                : .failure(Failure.payloadDoesNotMatchRequest)
        case let .failure(error):
            validatedResult = .failure(error)
        }

        var nextWindow = window
        var nextFailures = failures
        if !job.obsolete && !isStopped {
            switch validatedResult {
            case let .success(payload): nextWindow.admit(request, payload: payload)
            case let .failure(error): nextFailures[key] = (request, error)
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
                return
            }
        } else {
            window = nextWindow
            failures = nextFailures
        }
        schedule()
    }

    private func stopForRuntimeShutdown() {
        guard !isStopped else { return }
        isStopped = true
        requested.removeAll(keepingCapacity: false)
        requestedByKey.removeAll(keepingCapacity: false)
        requestedGenerationsByID.removeAll(keepingCapacity: false)
        failures.removeAll(keepingCapacity: false)
        for (key, job) in Array(jobs) where !job.obsolete {
            jobs[key]?.obsolete = true
            job.handle.cancel()
        }
    }
}

private final class SectorCompletionState: @unchecked Sendable {
    private let lock = NSLock()
    private var handled = false
    private var completionCallbackRan = false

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

private final class SectorCompletionHandler<Payload: Sendable>: @unchecked Sendable {
    let operation: @Sendable (Result<Payload, any Error>) async -> Void

    init(_ operation: @escaping @Sendable (Result<Payload, any Error>) async -> Void) {
        self.operation = operation
    }
}
