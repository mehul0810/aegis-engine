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
        guard let stream = Stream(maximumSectors: 3, maximumSectorBytes: sectorBytes,
                                  maximumResidentBytes: 3 * sectorBytes, maximumConcurrentLoads: 2,
                                  validate: validate, load: load) else { return nil }
        self.stream = stream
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
    func drain(_ requests: [Stream.Request]) async {
        poll(requests)
        await work?.value
        await stream.waitForLoads()
        poll(requests)
        await work?.value
    }

    func finishPoll() async { await work?.value }

    private func refresh() async {
        defer { work = nil }
        let requests = desired
        if applied != requests {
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
        settled = usage.loadingCount == 0
    }

    private func updateReady(_ available: [Int: SectorRouteMesh]) {
        guard available != ready else { return }
        ready = available
        revision &+= 1
    }
}
