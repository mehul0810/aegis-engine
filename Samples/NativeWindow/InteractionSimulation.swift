import AegisCore
import AegisPhysics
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
    private(set) var pose: SceneRenderPose
    private(set) var cell: UInt64 = 1
    var tickCount: UInt64 { entities.completedTicks }
    var ready: Bool { stationaryTicks >= 12 }

    init() throws {
        let world = try PhysicsWorld(maxBodies: 4)
        let surface = PhysicsSurface(friction: 1, restitution: 0.15)
        _ = try world.createBox(position: [0, Self.floorHeight - 0.5, -3],
                                halfExtent: [8, 0.5, 7], motion: .stationary,
                                surface: surface)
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
        self.body = body
        self.entities = entities
        self.entity = entity
        self.pose = pose
        self.lastPosition = initial
    }

    /// A launch is accepted only after the box settles. This prevents key repeat
    /// or input accumulated in flight from adding unbounded energy.
    func step(launch: Bool) throws {
        if launch && stationaryTicks >= 12 {
            // Correct slow drift over repeated launches by choosing the inward direction.
            if lastPosition.x < 1.2 { direction = 1 }
            if lastPosition.x > 4.0 { direction = -1 }
            try world.applyImpulse([direction * 3, 2, 0], to: body)
            direction = -direction
            stationaryTicks = 0
        }
        try world.step(seconds: Self.stepSeconds)
        let transform = try world.transform(of: body)
        let point = transform.position
        guard point.x.isFinite, point.y.isFinite, point.z.isFinite,
              (0.3...6.0).contains(point.x), (-1.3...3.0).contains(point.y),
              (-7.0 ... -4.4).contains(point.z) else { throw Failure.outOfBounds }
        let displacement = simd_length(point - lastPosition)
        let resting = abs(point.y - (Self.floorHeight + Self.boxHalfExtent)) < 0.05 && displacement < 0.001
        stationaryTicks = resting ? min(12, stationaryTicks + 1) : 0
        lastPosition = point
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
        func replay() throws -> [(SceneRenderPose, UInt64)] {
            let simulation = try InteractionSimulation()
            var results: [(SceneRenderPose, UInt64)] = []
            results.reserveCapacity(1_800)
            var visited: Set<UInt64> = [simulation.cell]
            var crossings = 0
            var previous = simulation.cell
            var highestY = simulation.pose.position.meters.y
            for tick in 0..<1_800 {
                let launch = tick.isMultiple(of: 180)
                guard !launch || simulation.ready else { throw Failure.verificationFailed }
                try simulation.step(launch: launch)
                if previous != simulation.cell { crossings += 1 }
                previous = simulation.cell
                visited.insert(simulation.cell)
                highestY = max(highestY, simulation.pose.position.meters.y)
                results.append((simulation.pose, simulation.cell))
            }
            guard simulation.tickCount == 1_800, visited == Set([1, 2]), crossings >= 2,
                  highestY > Double(floorHeight + boxHalfExtent) + 0.1 else {
                throw Failure.verificationFailed
            }
            return results
        }
        let first = try replay()
        let second = try replay()
        guard first.count == second.count,
              zip(first, second).allSatisfy({ $0.0.0 == $0.1.0 && $0.0.1 == $0.1.1 }) else {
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
