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
    private let jobSystem: EngineJobSystem
    private let ownsJobSystem: Bool
    private let load: Load
    private let validate: Validate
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
                maximumConcurrentJobs: maximumConcurrentLoads, maximumQueuedJobs: maximumSectors
            ) else { return nil }
            scheduler = EngineJobSystem(configuration: configuration)
        }
        self.window = window
        maximumLoads = maximumConcurrentLoads
        self.maximumResidentBytes = maximumResidentBytes
        self.jobSystem = scheduler
        ownsJobSystem = jobSystem == nil
        self.validate = validate
        self.load = load
    }

    deinit {
        for job in jobs.values { job.handle.cancel() }
        if ownsJobSystem {
            let jobSystem = jobSystem
            Task { await jobSystem.shutdown() }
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
        schedule()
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
                let handle = try jobSystem.submit(qos: .utility) { [load] in
                    try Task.checkCancellation()
                    return try await load(request)
                }
                let completion = Task.detached(priority: .utility) { [weak self] in
                    let result: Result<Payload, any Error>
                    do { result = .success(try await handle.value()) }
                    catch { result = .failure(error) }
                    if let self { await self.finish(key, request: request, result: result) }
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
        if !job.obsolete {
            switch result {
            case let .success(payload):
                guard validate(request, payload) else {
                    failures[key] = (request, Failure.payloadDoesNotMatchRequest)
                    schedule()
                    return
                }
                window.admit(request, payload: payload)
            case let .failure(error): failures[key] = (request, error)
            }
        }
        schedule()
    }
}
