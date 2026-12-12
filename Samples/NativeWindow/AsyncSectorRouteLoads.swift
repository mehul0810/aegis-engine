import AegisCore
import AegisMetal

struct SectorRouteMesh: Equatable, Sendable {
    typealias Lane = WorldSectorGeneration<SceneMeshResourceTable.Entry, ClosedRange<Double>, WalkabilityTile>

    let handle: SceneMeshResourceTable.Handle
    let lane: Lane?
    var mesh: SceneMesh? { lane?.render.payload.mesh }

    init(handle: SceneMeshResourceTable.Handle) {
        self.handle = handle
        lane = nil
    }

    init(lane: Lane) {
        handle = lane.render.payload.handle
        self.lane = lane
    }

    // The bundled lane is immutable within a manifest revision. Store the payload,
    // never the activation snapshot that a submitted frame must be able to retire.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.handle == rhs.handle && lhs.lane?.manifest == rhs.lane?.manifest && lhs.mesh == rhs.mesh
    }
}

/// Main-actor mirror for the sample reducer. Only one polling task can be live.
@MainActor
final class AsyncSectorRouteLoads {
    typealias Stream = WorldSectorStream<Int, SectorRouteMesh>

    private let stream: Stream
    private let budget: ResourceResidencyBudget
    private var desired: [Stream.Request] = []
    private var applied: [Stream.Request]?
    private var settled = false
    private var work: Task<Void, Never>?
    private(set) var ready: [Int: SectorRouteMesh] = [:]
    private(set) var revision = 0

    init?(sectorBytes: Int, streamedGeometry: Bool, load: @escaping Stream.Load) {
        let validate: Stream.Validate = { request, payload in
            guard let lane = payload.lane else { return !streamedGeometry }
            guard streamedGeometry, let id = UInt64(exactly: request.id) else { return false }
            return lane.manifest.matchesRequest(sectorID: id, generationID: request.generationID,
                                                origin: request.origin, residentBytes: request.residentBytes)
        }
        // This budget covers stream-owned payload reservations only. The renderer
        // retains and accounts for its own mesh generations after stream eviction.
        guard sectorBytes > 0, sectorBytes <= Int.max / 3,
              let limits = ResourceResidencyBudgetLimits(
                maximumDecodePeakEstimatedBytes: 0, maximumStagingEstimatedBytes: 2 * sectorBytes,
                maximumResidentEstimatedBytes: 3 * sectorBytes, maximumInFlightRetirementEstimatedBytes: 0,
                maximumTotalEstimatedBytes: 3 * sectorBytes, maximumTotalLogicalBytes: 3 * sectorBytes,
                maximumLiveLeaseCount: 3) else { return nil }
        let budget = ResourceResidencyBudget(limits: limits)
        guard let stream = Stream(maximumSectors: 3, maximumSectorBytes: sectorBytes,
                                  maximumResidentBytes: 3 * sectorBytes, maximumConcurrentLoads: 2,
                                  residencyBudget: budget, validate: validate, load: load) else { return nil }
        self.stream = stream
        self.budget = budget
    }

    /// The native sample already has this bundled tile before the actor starts.
    func showInitial(_ request: Stream.Request, payload: SectorRouteMesh) {
        updateReady([request.id: payload])
    }

    func poll(_ requests: [Stream.Request]? = nil) {
        if let requests, desired != requests {
            desired = requests
            settled = false
            let ids = Set(requests.map(\.id))
            updateReady(ready.filter { ids.contains($0.key) })
        }
        guard work == nil, !settled else { return }
        work = Task { [weak self] in await self?.refresh() }
    }

    /// Lets the headless check settle its scripted loads outside the frame callback.
    func drain(_ requests: [Stream.Request]) async throws {
        poll(requests)
        await work?.value
        await stream.waitForLoads()
        poll(requests)
        await work?.value
        let usage = await stream.usage
        let snapshot = budget.snapshot
        guard usage.loadingCount == 0, usage.deferredCount == 0, usage.residentCount == requests.count,
              snapshot.staging.estimatedByteCount == 0, snapshot.liveLeaseCount == usage.residentCount,
              snapshot.resident.estimatedByteCount == usage.residentBytes else {
            throw RenderError.badCommand("Sector reservations did not settle to the requested window")
        }
    }

    func finishPoll() async { await work?.value }

    private func refresh() async {
        defer { work = nil }
        let requests = desired
        let previousUsage = await stream.usage
        if applied != requests || previousUsage.deferredCount > 0 {
            do {
                try await stream.update(requests)
                applied = requests
            } catch {
                if desired == requests { settled = true }
                return
            }
        }
        // Read usage first. If there is still work, refresh again on a later tick,
        // even when the payload arrives during the per-sector reads below.
        let usage = await stream.usage
        var available = ready
        for request in requests {
            if let payload = await stream.payload(for: request) {
                available[request.id] = payload
            }
        }
        guard desired == requests else { return }
        updateReady(available)
        settled = usage.loadingCount == 0 && usage.deferredCount == 0
    }

    private func updateReady(_ available: [Int: SectorRouteMesh]) {
        guard available != ready else { return }
        ready = available
        revision &+= 1
    }
}
