import AegisCore
import AegisMetal
import Dispatch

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
    private var requestedAt: UInt64?
    private var settledAt: UInt64?
    private var pendingHandoff: (request: Stream.Request, admitted: Bool)?
    private var retryCandidate: Stream.Request?
    private(set) var lastHandoff: (request: Stream.Request, prior: Stream.PriorLoad)?
    private(set) var lastAdmission: Bool?
    var measuresSettlement = false

    func takeSettlement(before update: UInt64) -> (start: UInt64, elapsed: UInt64)? {
        guard settled, work == nil, let requestedAt, let settledAt,
              settledAt <= update, ready.count == desired.count else { return nil }
        self.requestedAt = nil
        return (requestedAt, settledAt - requestedAt)
    }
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
            if measuresSettlement {
                requestedAt = DispatchTime.now().uptimeNanoseconds
                settledAt = nil
                lastAdmission = nil
            }
            settled = false
            let ids = Set(requests.map(\.id))
            updateReady(ready.filter { ids.contains($0.key) })
        }
        guard work == nil, !settled else { return }
        work = Task { [weak self] in await self?.refresh() }
    }

    /// Lets the headless check settle its scripted loads outside the frame callback.
    func drain(_ requests: [Stream.Request]) async throws {
        // Finish any admission in progress, then join the required window
        // and at most one retry of a failed speculative generation.
        await work?.value
        poll(requests)
        await work?.value
        for _ in 0..<2 {
            await stream.waitForLoads()
            poll(requests)
            await work?.value
            if settled { break }
        }
        let usage = await stream.usage
        let snapshot = budget.snapshot
        guard usage.loadingCount == 0, usage.deferredCount == 0, usage.residentCount == requests.count,
              snapshot.staging.estimatedByteCount == 0, snapshot.liveLeaseCount == usage.residentCount,
              snapshot.resident.estimatedByteCount == usage.residentBytes else {
            throw RenderError.badCommand("Sector reservations did not settle to the requested window")
        }
    }

    /// One admission task shares the ordinary polling slot. No payload is
    /// published until the required window requests this exact generation.
    func schedulePrefetch(_ next: Stream.Request, decision: OptionalWorkOrchestrator.Coordinator.Decision) {
        guard settled, work == nil, applied == desired, ready[next.id] == nil else { return }
        let required = desired
        work = Task { [weak self, stream] in
            defer { self?.work = nil }
            guard self?.desired == required else { return }
            do {
                let target = try await stream.update(required: required, optional: [next], decision: decision,
                                                     now: { DispatchTime.now().uptimeNanoseconds })
                let usage = await stream.usage
                let admitted = target.contains(next) && usage.deferredCount == 0
                self?.applied = target
                self?.pendingHandoff = (next, admitted)
                self?.lastHandoff = nil
                if self?.desired == required { self?.lastAdmission = admitted }
            } catch {
                // The next required update remains authoritative on denial.
                self?.applied = nil
                self?.settled = false
            }
        }
    }

    /// Headless negative control. The fixture rejects this one speculative load.
    func verifyFailedPrefetch(_ next: Stream.Request) async throws {
        let (policy, configuration) = try InteractionSimulation.optionalBudget()
        var coordinator = OptionalWorkOrchestrator.Coordinator(policy: policy)
        var memory = ResourcePressurePolicy(configuration: configuration)
        let now = DispatchTime.now().uptimeNanoseconds
        let pressure = memory.evaluate(.init(residency: ResourceResidencyBudget(limits: configuration.budgetLimits).snapshot,
                                             systemPressure: nil, monotonicTimeNanoseconds: now))
        guard let decision = coordinator.evaluateDetailed(pressure: pressure, cpuRatio: 0.1, gpuRatio: 0.1,
            storageRatio: 0.1, thermalLimited: false, sampledAt: now, now: now, maximumAge: 1_000_000_000,
            activePhysics: 0, physicsBytes: 0, streamingBytes: UInt64(next.residentBytes),
            currentRank: 0, minimumRank: 0, preferredRank: 0, overlapBytes: 1, transitionCooldown: 0)
        else { throw RenderError.resources }
        let previous = ready
        schedulePrefetch(next, decision: decision)
        await finishPoll()
        await stream.waitForLoads()
        guard lastAdmission == true, await stream.loadError(for: next) != nil, ready == previous,
              budget.snapshot.liveLeaseCount == previous.count else {
            throw RenderError.badCommand("Failed prefetch disturbed required residency")
        }
    }

    /// Offscreen replay only. The next window will require this generation.
    /// Keep the mirror unchanged until that handoff, even if the load finishes early.
    func prefetch(_ next: Stream.Request, decision: OptionalWorkOrchestrator.Coordinator.Decision) async throws -> Bool {
        guard settled, work == nil, applied == desired, ready[next.id] == nil,
              desired.count == ready.count else { throw RenderError.resources }
        let required = desired
        guard await stream.payload(for: next) == nil else { throw RenderError.resources }
        func permitsLoad() -> Bool {
            let grant = decision.plan.streamingPressureDecision(atMonotonicTimeNanoseconds: DispatchTime.now().uptimeNanoseconds)
            guard case let .allow(limit) = grant.optionalAdmission else { return false }
            return limit >= UInt64(next.residentBytes)
        }
        let permittedBefore = permitsLoad()
        let target = try await stream.update(required: required, optional: [next], decision: decision,
                                             now: { DispatchTime.now().uptimeNanoseconds })
        let usage = await stream.usage
        let admitted = target.contains(next) && usage.deferredCount == 0
        // The decision can expire during the actor hop but cannot regain freshness.
        guard admitted ? permittedBefore : !permitsLoad() else { throw RenderError.resources }
        await stream.waitForLoads()
        let resident = await stream.payload(for: next) != nil
        guard desired == required, ready[next.id] == nil, resident == admitted,
              budget.snapshot.liveLeaseCount == required.count + (resident ? 1 : 0) else { throw RenderError.resources }
        for request in required {
            guard let payload = await stream.payload(for: request), payload == ready[request.id] else {
                throw RenderError.badCommand("Prefetch displaced a required sector")
            }
        }
        applied = target
        pendingHandoff = (next, admitted)
        lastHandoff = nil
        return resident
    }

    func finishPoll() async { await work?.value }

    private func refresh() async {
        defer { work = nil }
        let requests = desired
        let previousUsage = await stream.usage
        guard desired == requests else { return }
        if pendingHandoff != nil || applied != requests || previousUsage.deferredCount > 0 {
            do {
                // Equal lists can still change ownership from optional to required.
                if let pending = pendingHandoff, let index = requests.firstIndex(of: pending.request) {
                    let prior = try await stream.updateRequired(requests,
                        retryingFailureOf: pending.admitted ? pending.request : nil)[index]
                    lastHandoff = (pending.request, prior)
                    retryCandidate = pending.admitted && prior == .loading ? pending.request : nil
                } else {
                    try await stream.update(requests)
                }
                pendingHandoff = nil
                applied = requests
            } catch {
                if desired == requests { settled = true }
                return
            }
        }
        // Read usage first. If there is still work, refresh again on a later tick,
        // even when the payload arrives during the per-sector reads below.
        let usage = await stream.usage
        if let speculative = retryCandidate, usage.loadingCount == 0 {
            // A reset can change the required window across either actor hop.
            // Do not lose its retry eligibility to a superseded refresh.
            guard desired == requests else { return }
            let failed = await stream.loadError(for: speculative) != nil
            guard desired == requests else { return }
            if failed, requests.contains(speculative) {
                do {
                    _ = try await stream.updateRequired(requests, retryingFailureOf: speculative)
                    retryCandidate = nil
                } catch {
                    applied = nil
                }
                return
            }
            retryCandidate = nil
        }
        var available = ready
        for request in requests {
            if let payload = await stream.payload(for: request) {
                available[request.id] = payload
            }
        }
        guard desired == requests else { return }
        updateReady(available)
        settled = usage.loadingCount == 0 && usage.deferredCount == 0
        if settled, requestedAt != nil { settledAt = DispatchTime.now().uptimeNanoseconds }
    }

    private func updateReady(_ available: [Int: SectorRouteMesh]) {
        guard available != ready else { return }
        ready = available
        revision &+= 1
    }
}
