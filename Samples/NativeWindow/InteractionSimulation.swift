import AegisCore
import AegisPhysics
import AegisMetal
import Metal
import simd

/// Small game-owned fixed-step fixture shared by the interactive sample and its
/// windowless verification. Cell selection and the box's behavior belong here.
@MainActor
final class InteractionSimulation {
    enum Failure: Error {
        case invalidFixture, unexpectedEntity, outOfBounds, verificationFailed
    }

    private static let stepSeconds: Float = 1.0 / 60.0
    private static let floorHeight: Float = -1.25
    private static let boxHalfExtent: Float = 0.86
    private static let splitX: Float = 2.0
    private let world: PhysicsWorld
    private let body: PhysicsBody
    private let entities: EntitySimulation
    private let entity: SimulationEntity
    private var lastPosition: SIMD3<Float>
    private var stationaryTicks = 12
    private var direction: Float = 1
    private var pedestrianMind: NPCDecision
    private let pedestrianGrid: NPCNavigationGrid
    private static let home = SIMD2<Float>(-3, -2)
    private(set) var pedestrianPosition = InteractionSimulation.home
    private(set) var pedestrianYaw: Float = 0
    private var walkingSpeed: Float = 0
    private var reactionTicks = 0
    private(set) var observation: NPCDecision.Sense?
    private(set) var pedestrianWalking = false
    private(set) var pedestrianAttentive = false
    private(set) var pose: SceneRenderPose
    private(set) var cell: UInt64 = 1
    var tickCount: UInt64 { entities.completedTicks }
    var ready: Bool { stationaryTicks >= 12 }

    var needsScratchRecovery: Bool { world.needsScratchRecovery }
    var peakOverflowBytes: Int { world.peakOverflowBytes }

    init(initialScratchLimit: Int = PhysicsWorld.scratchAllocatorCapacityBytesPerWorld) throws {
        guard let mind = NPCDecision(memoryCapacity: 4, memoryTicks: 70, sightRadius: 8, cosHalfFOV: 0),
              let grid = NPCNavigationGrid(revision: 1, width: 11, height: 1,
                                           walkable: Array(repeating: true, count: 11), blockers: []) else {
            throw Failure.invalidFixture
        }
        let world = try PhysicsWorld(maxBodies: 4)
        if initialScratchLimit < PhysicsWorld.scratchAllocatorCapacityBytesPerWorld {
            try world.reserveScratchOverflow()
        }
        try world.setScratchWorkingLimit(bytes: initialScratchLimit)
        let surface = PhysicsSurface(friction: 1, restitution: 0.15)
        // Match the two floor slabs to the active-cell boundary.
        let left = (8 + Self.splitX) / 2, right = (8 - Self.splitX) / 2
        let floor = try world.createCompound(position: [0, Self.floorHeight - 0.5, -3], parts: [
            .box(offset: [-right, 0, 0], halfExtent: [left, 0.5, 7]),
            .box(offset: [left, 0, 0], halfExtent: [right, 0.5, 7])
        ], motion: .stationary, surface: surface)
        for x in [Self.splitX - 0.5, Self.splitX + 0.5] {
            guard let hit = try world.raycast(from: [x, 0, -5.7], displacement: [0, -2, 0]),
                  hit.body == floor, abs(hit.position.y - Self.floorHeight) < 0.001 else {
                throw Failure.invalidFixture
            }
        }
        let initial: SIMD3<Float> = [1.35, Self.floorHeight + Self.boxHalfExtent, -5.7]
        let body = try world.createBox(position: initial, halfExtent: SIMD3(repeating: Self.boxHalfExtent),
                                       motion: .dynamic, mass: 1, surface: surface)
        guard let position = WorldPosition(meters: SIMD3<Double>(initial)),
              let pose = SceneRenderPose(position: position, orientation: .identity,
                                         scale: SIMD3(repeating: Self.boxHalfExtent)) else {
            throw Failure.invalidFixture
        }
        let entities = try EntitySimulation(capacity: 1, maximumCellsPerTick: 1,
            maximumCandidatesPerTick: 1, maximumMutationsPerTick: 1, maximumQueuedDestructions: 1)
        let entity = try entities.create(.init(pose: pose, cell: 1, activation: .active))
        self.world = world
        self.pedestrianMind = mind
        self.pedestrianGrid = grid
        self.body = body
        self.entities = entities
        self.entity = entity
        self.pose = pose
        self.lastPosition = initial
    }

    /// The lab owns the entire primary arena. Retry a refused tick once against
    /// that funded capacity before the input host consumes its pending action.
    func stepWithRecovery(launch: Bool) throws {
        do {
            try step(launch: launch)
        } catch PhysicsError.capacityReached where world.needsScratchRecovery {
            try world.setScratchWorkingLimit(bytes: PhysicsWorld.scratchAllocatorCapacityBytesPerWorld)
            try step(launch: launch)
        }
    }

    /// A launch is accepted only after the box settles. This prevents key repeat
    /// or input accumulated in flight from adding unbounded energy.
    func step(launch: Bool, scratchBudgetBytes: Int = PhysicsWorld.rigidStepScratchBoundBytes) throws {
        var launched = false
        if launch && stationaryTicks >= 12 {
            // Correct slow drift over repeated launches by choosing the inward direction.
            var launchDirection = direction
            if lastPosition.x < 1.2 { launchDirection = 1 }
            if lastPosition.x > 4.0 { launchDirection = -1 }
            try world.step(seconds: Self.stepSeconds, scratchBudgetBytes: scratchBudgetBytes,
                           applyingImpulse: (body, [launchDirection * 3, 2, 0]))
            launched = true
            direction = -launchDirection
            stationaryTicks = 0
        } else {
            try world.step(seconds: Self.stepSeconds, scratchBudgetBytes: scratchBudgetBytes)
        }
        let transform = try world.transform(of: body)
        let point = transform.position
        guard point.x.isFinite, point.y.isFinite, point.z.isFinite,
              (0.3...6.0).contains(point.x), (-1.3...3.0).contains(point.y),
              (-7.0 ... -4.4).contains(point.z) else { throw Failure.outOfBounds }
        let displacement = simd_length(point - lastPosition)
        let resting = abs(point.y - (Self.floorHeight + Self.boxHalfExtent)) < 0.05 && displacement < 0.001
        stationaryTicks = resting ? min(12, stationaryTicks + 1) : 0
        lastPosition = point
        // Project a point of interest onto the safe walkway in front of the
        // display. Never send a pedestrian into the moving body's collision lane.
        let observer = SIMD2<Int>(Int((pedestrianPosition.x + 4).rounded()), 0)
        let goal = SIMD2<Int>(Int((point.x + 4).rounded()), 0)
        if launched { reactionTicks = 12 }
        let moving = displacement > 0.008
        let events: [NPCDecision.Stimulus] = [.init(id: 1, cell: goal,
            visible: moving && !launched, hearingRadius: launched ? 10 : 0, strength: 1)]
        let eye = pedestrianPosition
        let decision = try pedestrianMind.advance(tick: entities.completedTicks + 1,
            observer: observer, facing: [Double(sin(pedestrianYaw)), Double(cos(pedestrianYaw))],
            stimuli: events, grid: pedestrianGrid, routeExpansionBudget: 11,
            hasLineOfSight: { _, _ in
                let ray = SIMD2<Float>(point.x, point.z) - eye
                let center = SIMD2<Float>(-1.25, -5.5) - eye
                let t = max(0, min(1, simd_dot(center, ray) / simd_length_squared(ray)))
                return simd_length_squared(center - ray * t) > 1.25 * 1.25
            }, utility: { memory, age in memory.strength * max(0, 1 - Double(age) / 70) })
        observation = decision.attention?.sense
        pedestrianAttentive = observation != nil
        var target = Self.home.x
        if case let .path(cells) = decision.route, let cell = cells.dropFirst().first {
            target = Float(cell.x - 4)
        } else if pedestrianAttentive {
            target = eye.x
        }
        let delta = target - eye.x
        let yaw: Float = abs(delta) < 0.001 ? 0 : (delta > 0 ? .pi / 2 : -.pi / 2)
        pedestrianYaw += max(-0.12, min(0.12, yaw - pedestrianYaw))
        let desired: Float = reactionTicks == 0 && abs(yaw - pedestrianYaw) < 0.4 ? 1.2 : 0
        if reactionTicks > 0 { reactionTicks -= 1 }
        walkingSpeed += max(-0.1, min(0.07, desired - walkingSpeed))
        let distance = min(abs(delta), walkingSpeed * Self.stepSeconds)
        pedestrianWalking = distance > 0.0001
        pedestrianPosition.x += delta < 0 ? -distance : distance
        guard let absolute = WorldPosition(meters: SIMD3<Double>(point)),
              let orientation = SceneRenderOrientation(xyzw: transform.rotation),
              let nextPose = SceneRenderPose(position: absolute, orientation: orientation,
                                             scale: SIMD3(repeating: Self.boxHalfExtent)),
              let origin = WorldPosition(meters: .zero) else { throw Failure.invalidFixture }
        let nextCell: UInt64 = point.x < Self.splitX ? 1 : 2
        _ = try entities.tick(seconds: Double(Self.stepSeconds), activeCells: [cell], origin: origin,
                              maximumAxisOffsetMeters: 16) { tick in
            guard tick.activeEntities.count == 1, tick.activeEntities[0].entity == entity else {
                throw Failure.unexpectedEntity
            }
            return [.set(entity, .init(pose: nextPose, cell: nextCell, activation: .active))]
        }
        pose = nextPose
        cell = nextCell
    }

    /// Verifies launch, both seam directions, repeated settled launches, bounds,
    /// and exact same-build replay. This does not exercise native presentation.
    static func verify() throws {
        func replay(refuseLaunch: Bool) throws -> [(SceneRenderPose, UInt64, SIMD2<Float>, Bool)] {
            let simulation = try InteractionSimulation()
            var results: [(SceneRenderPose, UInt64, SIMD2<Float>, Bool)] = []
            results.reserveCapacity(1_800)
            var visited: Set<UInt64> = [simulation.cell]
            var crossings = 0
            var previous = simulation.cell
            var highestY = simulation.pose.position.meters.y
            var heard = false, saw = false, forgot = false, walked = false
            var returnStartDistance: Float = 0, returnEndDistance: Float = 0
            for tick in 0..<1_800 {
                let launch = tick.isMultiple(of: 180)
                guard !launch || simulation.ready else { throw Failure.verificationFailed }
                if refuseLaunch && (tick == 0 || tick == 180) {
                    let world = simulation.world
                    let velocity = try world.velocity(at: simulation.lastPosition, of: simulation.body)
                    let direction = simulation.direction
                    let observer = simulation.pedestrianPosition
                    let sense = simulation.observation
                    if tick == 180 { try world.setScratchWorkingLimit(bytes: 1) }
                    do {
                        let grant = PhysicsWorld.rigidStepScratchBoundBytes - (tick == 0 ? 1 : 0)
                        try simulation.step(launch: true, scratchBudgetBytes: grant)
                        throw Failure.verificationFailed
                    } catch PhysicsError.capacityReached { }
                    guard simulation.tickCount == UInt64(tick), simulation.ready,
                          simulation.direction == direction, simulation.pedestrianPosition == observer,
                          simulation.observation == sense,
                          try world.velocity(at: simulation.lastPosition, of: simulation.body) == velocity
                    else { throw Failure.verificationFailed }
                    try world.setScratchWorkingLimit(bytes: PhysicsWorld.scratchAllocatorCapacityBytesPerWorld)
                }
                try simulation.step(launch: launch)
                if previous != simulation.cell { crossings += 1 }
                previous = simulation.cell
                visited.insert(simulation.cell)
                highestY = max(highestY, simulation.pose.position.meters.y)
                heard = heard || simulation.observation == .hearing
                saw = saw || simulation.observation == .sight
                guard simd_distance(simulation.pedestrianPosition, [-1.25, -5.5]) > 1.75,
                      tick >= 12 || simulation.pedestrianPosition == home else { throw Failure.verificationFailed }
                forgot = forgot || (heard && !simulation.pedestrianAttentive)
                walked = walked || simulation.pedestrianWalking
                let homeDistance = simd_length(simulation.pedestrianPosition - home)
                if tick == 120 { returnStartDistance = homeDistance }
                if tick == 179 { returnEndDistance = homeDistance }
                results.append((simulation.pose, simulation.cell, simulation.pedestrianPosition,
                                simulation.pedestrianAttentive))
            }
            guard simulation.tickCount == 1_800, visited == Set([1, 2]), crossings >= 2,
                  highestY > Double(floorHeight + boxHalfExtent) + 0.1,
                  heard, saw, forgot, walked, returnStartDistance > 0.1, returnEndDistance < returnStartDistance else {
                throw Failure.verificationFailed
            }
            return results
        }
        let first = try replay(refuseLaunch: false)
        let second = try replay(refuseLaunch: true)
        guard first.count == second.count,
              zip(first, second).allSatisfy({ $0.0.0 == $0.1.0 && $0.0.1 == $0.1.1 &&
                  $0.0.2 == $0.1.2 && $0.0.3 == $0.1.3 }) else {
            throw Failure.verificationFailed
        }
    }
}

extension InteractionSimulation {
    /// Exercise the asynchronous loader and the synchronous collision boundary together.
    /// The game chooses which floor stays mandatory until the next floor is ready.
    static func verifyStreamedCollision() async throws {
        typealias Sectors = PhysicsCollisionSectors<Int>
        typealias Stream = WorldSectorStream<Int, Sectors.Mesh>
        let bytes = 4 * MemoryLayout<SIMD3<Float>>.stride + 6 * MemoryLayout<UInt32>.stride
        let base: Double = 1e12
        guard let origin = WorldPosition(meters: [base, 0, 0]),
              let left = WorldPosition(meters: [base - 1, 0, 0]),
              let right = WorldPosition(meters: [base + 1, 0, 0]),
              let stream = Stream(maximumSectors: 2, maximumSectorBytes: bytes,
                                  maximumResidentBytes: 2 * bytes, maximumConcurrentLoads: 1,
                                  load: { _ in
            Sectors.Mesh(position: .zero, vertices: [[-1, 0, -1], [-1, 0, 1], [1, 0, 1], [1, 0, -1]],
                         indices: [0, 1, 2, 0, 2, 3], surface: .init(friction: 0))
        }) else { throw Failure.invalidFixture }
        let budget = try PhysicsScratchBudget(limitBytes: PhysicsWorld.scratchAllocatorCapacityBytesPerWorld)
        let world = try PhysicsWorld(maxBodies: 4, scheduling: .serial, scratchBudget: budget)
        let sectors = try Sectors(world: world, maximumSectors: 2, maximumEstimatedBytes: 3 * bytes)
        let a = Stream.Request(id: 1, origin: left, residentBytes: bytes)
        let b = Stream.Request(id: 2, origin: right, residentBytes: bytes)
        let tickets = try [sectors.request(a.id), sectors.request(b.id)]
        try await stream.update([a, b])
        await stream.waitForLoads()
        for (request, ticket) in zip([a, b], tickets) {
            guard let mesh = await stream.payload(for: request),
                  let local = await stream.localOrigin(for: request, relativeTo: origin,
                                                       maximumAxisOffsetMeters: 2) else {
                throw Failure.verificationFailed
            }
            try sectors.activate(.init(position: local + mesh.position, vertices: mesh.vertices,
                                       indices: mesh.indices, rotation: mesh.rotation, surface: mesh.surface),
                                 using: ticket)
        }
        let ball = try world.createSphere(position: [-0.8, 0.3, 0], radius: 0.25, motion: .dynamic,
                                          surface: .init(friction: 0))
        try world.applyImpulse([2, 0, 0], to: ball)
        for _ in 0..<45 {
            try world.step(seconds: stepSeconds)
            guard try world.transform(of: ball).position.y > 0.19 else { throw Failure.verificationFailed }
        }
        guard try world.transform(of: ball).position.x > 0.3 else { throw Failure.verificationFailed }
        try sectors.unload(a.id)
        try await stream.update([b])
        guard try world.raycast(from: [-1, 2, 0], displacement: [0, -4, 0], filter: .stationary) == nil,
              try world.raycast(from: [1, 2, 0], displacement: [0, -4, 0], filter: .stationary) != nil else {
            throw Failure.verificationFailed
        }
        try sectors.unload(b.id)
        try await stream.update([])
    }
}


extension InteractionSimulation {
    static func optionalBudget() throws -> (OptionalWorkOrchestrator, ResourcePressurePolicy.Configuration) {
        guard let limits = ResourceResidencyBudgetLimits(maximumDecodePeakEstimatedBytes: 100,
                  maximumStagingEstimatedBytes: 100, maximumResidentEstimatedBytes: 100,
                  maximumInFlightRetirementEstimatedBytes: 100, maximumTotalEstimatedBytes: 100,
                  maximumTotalLogicalBytes: 100, maximumLiveLeaseCount: 8),
              let configuration = ResourcePressurePolicy.Configuration(budgetLimits: limits,
                  engineEstimateThresholds: .init(lowWaterBytes: 20, warningBytes: 60, criticalBytes: 80)!,
                  maximumOptionalAdmissionEstimatedBytes: 25, maximumResidencyReductionEstimatedBytes: 20,
                  minimumRecoverySamples: 2, recoveryCooldownNanoseconds: 0, observesSystemPressure: false),
              let orchestrator = OptionalWorkOrchestrator(maximumPhysicsBodies: 1, maximumPhysicsChanges: 1,
                                                           cpuWarningRatio: 0.8, cpuCriticalRatio: 1) else {
            throw Failure.invalidFixture
        }
        return (orchestrator, configuration)
    }

    /// Deterministic budget replay for optional sector and physics owners.
    static func verifyOptionalWork(vehicleSlot: VehicleSlot? = nil) async throws {
        typealias Stream = WorldSectorStream<Int, Int>
        guard let origin = WorldPosition(meters: .zero) else { throw Failure.invalidFixture }
        let (orchestrator, configuration) = try optionalBudget()
        let limits = configuration.budgetLimits
        if let vehicleSlot {
            try verifyVehicleRestart(policy: orchestrator, configuration: configuration, slot: vehicleSlot)
            return
        }
        let ledger = ResourceResidencyBudget(limits: limits)
        guard let stream = Stream(maximumSectors: 3, maximumSectorBytes: 10,
                                  maximumResidentBytes: 30, maximumConcurrentLoads: 1,
                                  residencyBudget: ledger, load: { $0.id }) else {
            throw Failure.invalidFixture
        }
        var policy = ResourcePressurePolicy(configuration: configuration)
        let pressure = policy.evaluate(.init(residency: ledger.snapshot, systemPressure: nil,
                                              monotonicTimeNanoseconds: 1))
        let world = try PhysicsWorld(maxBodies: 2, gravity: .zero)
        let mandatory = try world.createBox(position: [0, -2, 0], halfExtent: [1, 0.5, 1], motion: .stationary)
        let lod = try OptionalPhysicsLOD<Int>(world: world, maximumEntries: 2)
        try lod.register(1, position: .zero, halfExtent: [0.1, 0.1, 0.1])
        try lod.register(2, position: [10, 0, 0], halfExtent: [0.1, 0.1, 0.1])
        let request = Stream.Request(id: 1, origin: origin, residentBytes: 10)
        let deferredRequest = Stream.Request(id: 2, origin: origin, residentBytes: 10)
        let cpuDeferredRequest = Stream.Request(id: 3, origin: origin, residentBytes: 10)
        var coordinator = OptionalWorkOrchestrator.Coordinator(policy: orchestrator)
        func tick(_ pressure: ResourcePressurePolicy.Decision, _ time: UInt64, active: Int,
                  cpu: Double = 0.5, gpu: Double = 0.5, overlap: UInt64 = 32_768)
            -> OptionalWorkOrchestrator.Coordinator.Decision? {
            coordinator.evaluateDetailed(pressure: pressure, cpuRatio: cpu, gpuRatio: gpu,
                storageRatio: 0.5, thermalLimited: false, sampledAt: time, now: time,
                maximumAge: 0, activePhysics: active, physicsBytes: 10, streamingBytes: 10,
                currentRank: 1, minimumRank: 0, preferredRank: 1,
                overlapBytes: overlap, transitionCooldown: 2)
        }
        guard let normal = tick(pressure, 1, active: 0)?.plan,
              normal.streamingAdmissionBytes == 10,
              normal.streamingPressureDecision(atMonotonicTimeNanoseconds: 1).optionalAdmission ==
                .allow(upToEstimatedBytes: 10) else {
            throw Failure.verificationFailed
        }
        let normalGrant = normal.physicsGrant(atMonotonicTimeNanoseconds: 1)
        guard normalGrant.admissionGranted else { throw Failure.verificationFailed }
        let admitted = try lod.update(observer: .zero,
                                      grant: .init(maxActive: normalGrant.maxActive,
                                                   maxChanges: normalGrant.maxChanges,
                                                   maxAdmissions: normalGrant.maxAdmissions))
        guard admitted.active == 1 else { throw Failure.verificationFailed }
        try await stream.update(required: [], optional: [request],
                                pressure: normal.streamingPressureDecision(atMonotonicTimeNanoseconds: 1))
        await stream.waitForLoads()
        let stressedPressure = policy.evaluate(.init(residency: ledger.snapshot, systemPressure: nil,
                                                       monotonicTimeNanoseconds: 2))
        guard await stream.payload(for: request) == 1,
              let replacement = tick(stressedPressure, 2, active: 1)?.plan,
              !replacement.physicsAdmissionGranted,
              replacement.physicsMaxChanges == 1,
              replacement.streamingAdmissionBytes == 10 else { throw Failure.verificationFailed }
        try await stream.update(required: [], optional: [request, deferredRequest],
                                pressure: replacement.streamingPressureDecision(atMonotonicTimeNanoseconds: 2))
        await stream.waitForLoads()
        let replacementGrant = replacement.physicsGrant(atMonotonicTimeNanoseconds: 2)
        let retired = try lod.update(observer: [10, 0, 0],
                                     grant: .init(maxActive: replacementGrant.maxActive,
                                                  maxChanges: replacementGrant.maxChanges,
                                                  maxAdmissions: replacementGrant.maxAdmissions))
        guard retired.active == 0, retired.demoted == 1,
              try lod.activeBody(for: 1) == nil, try lod.activeBody(for: 2) == nil,
              await stream.payload(for: request) == 1,
              await stream.payload(for: deferredRequest) == 2 else { throw Failure.verificationFailed }

        let promotionPressure = policy.evaluate(.init(residency: ledger.snapshot, systemPressure: nil,
                                                        monotonicTimeNanoseconds: 3))
        guard let promotion = tick(promotionPressure, 3, active: 0)?.plan,
              promotion.physicsAdmissionGranted else { throw Failure.verificationFailed }
        let promotionGrant = promotion.physicsGrant(atMonotonicTimeNanoseconds: 3)
        guard promotionGrant.admissionGranted else { throw Failure.verificationFailed }
        let promoted = try lod.update(observer: [10, 0, 0],
                                      grant: .init(maxActive: promotionGrant.maxActive,
                                                   maxChanges: promotionGrant.maxChanges,
                                                   maxAdmissions: promotionGrant.maxAdmissions))
        guard promoted.active == 1, try lod.activeBody(for: 1) == nil,
              try lod.activeBody(for: 2) != nil else { throw Failure.verificationFailed }

        let cpuPressure = policy.evaluate(.init(residency: ledger.snapshot, systemPressure: nil,
                                                 monotonicTimeNanoseconds: 4))
        guard let cpuDecision = tick(cpuPressure, 4, active: 1, cpu: 1.2),
              cpuDecision.bottleneck == .cpu, cpuDecision.renderOffer == nil else {
            throw Failure.verificationFailed
        }
        let stressed = cpuDecision.plan
        try verifyDetail(healthy: normal, stressed: stressed)
        try verifyVehicleCrossing(policy: orchestrator, configuration: configuration)
        guard stressed.streamingAdmissionBytes == 0 else { throw Failure.verificationFailed }
        let stressedGrant = stressed.physicsGrant(atMonotonicTimeNanoseconds: 4)
        let reduced = try lod.update(observer: [10, 0, 0],
                                     grant: .init(maxActive: stressedGrant.maxActive,
                                                  maxChanges: stressedGrant.maxChanges,
                                                  maxAdmissions: stressedGrant.maxAdmissions))
        try await stream.update(required: [], optional: [request, deferredRequest, cpuDeferredRequest],
                                pressure: stressed.streamingPressureDecision(atMonotonicTimeNanoseconds: 4))
        await stream.waitForLoads()
        guard reduced.active == 0, try world.transform(of: mandatory).position.y == -2,
              await stream.payload(for: request) == 1,
              await stream.payload(for: deferredRequest) == 2,
              await stream.payload(for: cpuDeferredRequest) == nil else {
            throw Failure.verificationFailed
        }
        try await stream.update([])

        // The renderer owns its separate heap budget, including old/new overlap.
        guard let device = MTLCreateSystemDefaultDevice() else {
            print("Render overlap skipped. Metal is unavailable.")
            return
        }
        let heaps = try SceneSnapshotRenderTargetResidencyBudget(maximumByteCount: 4 << 20)
        func exerciseOverlap() throws {
            let current = try SceneSnapshotRenderTargetSet(device: device, colorPixelFormat: .bgra8Unorm_srgb,
                width: 96, height: 96, residencyBudget: heaps)
            let gpuPressure = policy.evaluate(.init(residency: ledger.snapshot, systemPressure: nil,
                                                    monotonicTimeNanoseconds: 5))
            guard let decision = tick(gpuPressure, 5, active: 0, gpu: 1.1),
                  decision.bottleneck == .gpu, let offer = decision.renderOffer,
                  decision.plan.streamingAdmissionBytes == 0 else { throw Failure.verificationFailed }
            let candidate = try current.resized(width: 64, height: 64)
            guard heaps.reservedByteCount >= current.allocatedByteCount + candidate.allocatedByteCount,
                  coordinator.beginRenderTransition(offer, reservedOverlapBytes: UInt64(candidate.allocatedByteCount),
                                                    at: 5),
                  candidate.width == 64 else { throw Failure.verificationFailed }

            // A revised estimate no longer fits the actual reservation. Keep the
            // current generation live and require a fresh offer after cooldown.
            func reevaluate(_ time: UInt64, overlap: UInt64) -> OptionalWorkOrchestrator.Coordinator.Decision? {
                let pressure = policy.evaluate(.init(residency: ledger.snapshot, systemPressure: nil,
                                                     monotonicTimeNanoseconds: time))
                return tick(pressure, time, active: 0, gpu: 1.1, overlap: overlap)
            }
            let reservation = UInt64(candidate.allocatedByteCount)
            guard reevaluate(6, overlap: reservation + 1) != nil,
                  !coordinator.isRenderTransitionValid(offer),
                  coordinator.finishRenderTransition(offer, succeeded: true, at: 6) == nil,
                  current.width == 96, let held = reevaluate(7, overlap: reservation), held.renderOffer == nil,
                  let retry = reevaluate(8, overlap: reservation)?.renderOffer,
                  coordinator.beginRenderTransition(retry, reservedOverlapBytes: reservation, at: 8),
                  coordinator.finishRenderTransition(retry, succeeded: true, at: 8) == 0,
                  try world.transform(of: mandatory).position.y == -2 else {
                throw Failure.verificationFailed
            }
            withExtendedLifetime((current, candidate)) {}
        }
        try exerciseOverlap()
        guard heaps.reservedByteCount == 0 else { throw Failure.verificationFailed }
        print("Render overlap passed. Shortfall rejected, retry admitted, reserved bytes 0.")
    }
}
