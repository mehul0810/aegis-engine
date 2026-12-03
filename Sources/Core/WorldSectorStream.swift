/// Asynchronously loads game-selected sectors. Order desired requests by priority.
/// The game supplies the loader and a conservative declared byte cost per payload.
public actor WorldSectorStream<ID: Hashable & Sendable, Payload: Sendable> {
    public typealias Request = WorldSectorWindow<ID, Payload>.Request
    public typealias Load = @Sendable (Request) async throws -> Payload

    public struct Usage: Equatable, Sendable {
        public let residentCount: Int
        public let residentBytes: Int
        public let loadingCount: Int
        public let loadingBytes: Int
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
    private var requested: [Request] = []
    private var jobs: [ID: Job] = [:]
    private var reservedBytes = 0
    private var failures: [ID: (request: Request, error: any Error)] = [:]

    public init?(maximumSectors: Int, maximumSectorBytes: Int, maximumResidentBytes: Int,
                 maximumConcurrentLoads: Int, jobSystem: EngineJobSystem? = nil,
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

    public func payload(for id: ID) -> Payload? { window.payload(for: id) }

    public func localOrigin(for id: ID, relativeTo origin: WorldPosition,
                            maximumAxisOffsetMeters: Double) -> SIMD3<Float>? {
        window.localOrigin(for: id, relativeTo: origin, maximumAxisOffsetMeters: maximumAxisOffsetMeters)
    }

    /// The error from the last attempt for a currently requested sector.
    public func loadError(for id: ID) -> (any Error)? { failures[id]?.error }

    /// Validates the whole request before changing the resident set or canceling any jobs.
    /// An obsolete job keeps its reservation until the supplied loader actually returns.
    /// Repeating the same request preserves failures unless retry is explicitly enabled.
    public func update(_ requested: [Request], retryFailedLoads: Bool = false) throws {
        try window.retainRequested(requested)
        self.requested = requested
        let wanted = Dictionary(uniqueKeysWithValues: requested.map { ($0.id, $0) })
        if retryFailedLoads {
            failures.removeAll(keepingCapacity: true)
        } else {
            failures = failures.filter { wanted[$0.key] == $0.value.request }
        }
        for (id, job) in jobs where !job.obsolete && wanted[id] != job.request {
            jobs[id]?.obsolete = true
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

    private func schedule() {
        for request in requested {
            guard jobs.count < maximumLoads else { return }
            guard !window.contains(request.id), jobs[request.id] == nil, failures[request.id] == nil else { continue }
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
                    if let self { await self.finish(request, result: result) }
                }
                jobs[request.id] = Job(request: request, handle: handle, completion: completion)
                reservedBytes += request.residentBytes
            } catch {
                failures[request.id] = (request, error)
            }
        }
    }

    private func finish(_ request: Request, result: Result<Payload, any Error>) {
        guard let job = jobs.removeValue(forKey: request.id) else { return }
        reservedBytes -= request.residentBytes
        if !job.obsolete {
            switch result {
            case let .success(payload): window.admit(request, payload: payload)
            case let .failure(error): failures[request.id] = (request, error)
            }
        }
        schedule()
    }
}
