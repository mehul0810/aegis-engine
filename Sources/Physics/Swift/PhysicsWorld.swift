import AegisPhysicsBridge
import Foundation
import simd

public struct PhysicsBody: Hashable, Sendable {
    fileprivate let world: UUID
    fileprivate let generation: UInt64
}

public struct PhysicsCharacter: Hashable, Sendable {
    fileprivate let world: UUID
    fileprivate let generation: UInt64
}

/// Opaque ownership of one successful seat admission. A later admission
/// of the same character to the same chassis has a distinct lease.
public struct VehicleSeatLease: Equatable, Sendable {
    public let chassis: PhysicsBody
    public let driver: PhysicsCharacter
    fileprivate let admission: UInt64
}

/// One capsule's input for a shared fixed tick. Velocity is relative to
/// supporting ground. A jump is requested only for the submitted tick.
public struct PhysicsCharacterInput: Equatable, Sendable {
    public let character: PhysicsCharacter
    public let horizontalVelocity: SIMD3<Float>
    public let headingRadians: Float
    public let jumpSpeed: Float

    public init(character: PhysicsCharacter, horizontalVelocity: SIMD3<Float>,
                headingRadians: Float, jumpSpeed: Float = 0) {
        self.character = character
        self.horizontalVelocity = horizontalVelocity
        self.headingRadians = headingRadians
        self.jumpSpeed = jumpSpeed
    }
}

public struct PhysicsTransform: Equatable, Sendable {
    public let position: SIMD3<Float>
    /// Quaternion components in x, y, z, w order.
    public let rotation: SIMD4<Float>
}

public struct PhysicsHit: Sendable {
    public let body: PhysicsBody
    public let fraction: Float
    /// Surface normal pointing away from the hit body.
    public let normal: SIMD3<Float>
}

public struct PhysicsOverlap: Sendable {
    public let body: PhysicsBody
    /// Distance along normal required to separate the query body, in metres.
    public let depth: Float
    public let normal: SIMD3<Float>
}

public enum PhysicsCharacterGroundState: Int32, Sendable {
    case onGround = 0
    case onSteepGround = 1
    case notSupported = 2
    case inAir = 3
}

public struct PhysicsCharacterState: Equatable, Sendable {
    public let transform: PhysicsTransform
    public let velocity: SIMD3<Float>
    public let groundNormal: SIMD3<Float>
    public let groundState: PhysicsCharacterGroundState
}

public enum PhysicsMotion: Sendable { case stationary, dynamic, kinematic, queryOnly }

/// A rigid child in the parent body's local coordinates, in metres.
public enum PhysicsCompoundPart: Sendable, Equatable {
    case box(offset: SIMD3<Float>, halfExtent: SIMD3<Float>, rotation: SIMD4<Float> = [0, 0, 0, 1])
    case sphere(offset: SIMD3<Float>, radius: Float)
}

/// Dimensionless contact properties. Values must be finite and in 0...1.
/// Jolt combines two bodies' friction using the geometric mean and restitution
/// using the maximum. These values do not apply a force to query-only sensors.
public struct PhysicsSurface: Equatable, Sendable {
    public let friction: Float
    public let restitution: Float

    public init(friction: Float = 0.2, restitution: Float = 0) {
        self.friction = friction
        self.restitution = restitution
    }
}

public enum PhysicsError: Error, Equatable {
    case invalidInput, capacityReached, invalidBody, invalidCharacter, requiresDynamicBody
    case charactersCannotBeCloned, simulationFailed
}

/// A caller-owned local frame. Each public operation is serialized per world.
/// The caller chooses the thread and cadence for synchronous fixed-step handoff;
/// the world does not create a background simulation thread. The per-call lock
/// does not make a multi-call tick atomic, so callers must order each tick's
/// movement inputs and `step` together on their simulation executor.
public final class PhysicsWorld: @unchecked Sendable {
    private struct Record { let native: UInt64; let motion: PhysicsMotion }
    private struct CharacterRecord {
        var native: UInt64
        let radius, halfHeight, slope, step: Float
        var snap: Float
    }
    private var seated: [PhysicsBody: (driver: PhysicsCharacter, anchor: SIMD3<Float>,
                                       record: CharacterRecord, seat: VehicleSeat, admission: UInt64)] = [:]
    private var nextSeatAdmission: UInt64 = 1
    public static let maximumCharacters = Int(AEGIS_PHYSICS_MAX_CHARACTERS)
    /// Process-wide slot cap. Each world takes one slot plus one for optional overflow.
    public static let maximumActiveWorlds = Int(aegis_physics_max_active_worlds())
    public static let scratchAllocatorCapacityBytesPerWorld = Int(AEGIS_PHYSICS_TEMP_ALLOCATOR_CAPACITY_BYTES)
    /// Conservative aligned scratch for one rigid solver step on this build.
    /// Excludes capsule movement, shape cooking, heap allocations and worker stacks.
    public static let rigidStepScratchBoundBytes = Int(aegis_physics_rigid_step_scratch_bound())
    /// Conservative temporary stack grant for a single capsule move, including
    /// stair and floor probes. Excludes persistent contacts and heap allocations.
    public static let characterMoveScratchBoundBytes = Int(aegis_physics_character_move_scratch_bound())
    /// A capsule move and rigid update run serially on the same temporary stack.
    public static let characterStepScratchBoundBytes = max(characterMoveScratchBoundBytes, rigidStepScratchBoundBytes)
    /// Raw hits per capsule contact query, including sensors and other capsules.
    public static let maximumCharacterHits = Int(AEGIS_PHYSICS_MAX_CHARACTER_HITS)
    private let lock = NSLock()
    private let identity = UUID()
    private let native: OpaquePointer
    private let maximumBodies: Int
    private let gravity: SIMD3<Float>
    private var nextCharacterGeneration: UInt64 = 0
    // Native tokens are process-wide, monotonically allocated and never reused.
    // A clone receives fresh tokens even when its Jolt body slots match the source.
    private var records: [UInt64: Record] = [:]
    private var characterRecords = Dictionary<UInt64, CharacterRecord>(minimumCapacity: PhysicsWorld.maximumCharacters)
    private var failed = false

    private let reservation: PhysicsScratchBudget.Reservation?
    public let scheduling: PhysicsScheduling
    public var reservedWorkers: Int {
        lock.lock()
        defer { lock.unlock() }
        return Int(aegis_physics_reserved_workers(native))
    }
    private var selectedWorkers = 0
    private var workerProfile: PhysicsWorkerProfile?

    /// Opt into matched worker selection or change workload at a tick boundary.
    /// The caller selects the profile. Serial worlds always stay serial.
    public func applyWorkerProfile(_ profile: PhysicsWorkerProfile) {
        lock.lock()
        defer { lock.unlock() }
        workerProfile = profile
    }

    private var spillReservation: PhysicsScratchBudget.Reservation?
    private var hasSpillArena = false
    private var scratchWorkingBytes = PhysicsWorld.scratchAllocatorCapacityBytesPerWorld
    private var contactStorage: [AegisContact] = []

    /// Number of worker threads made available to Jolt during the last successful step.
    public var lastStepWorkerCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return selectedWorkers
    }

    public convenience init(maxBodies: Int, gravity: SIMD3<Float> = [0, -9.81, 0]) throws {
        try self.init(maxBodies: maxBodies, gravity: gravity, scheduling: .serial)
    }

    public convenience init(maxBodies: Int, gravity: SIMD3<Float> = [0, -9.81, 0],
                scheduling: PhysicsScheduling, scratchBudget: PhysicsScratchBudget? = nil) throws {
        try self.init(maxBodies: maxBodies, gravity: gravity, scheduling: scheduling,
                      workerProfile: nil, scratchBudget: scratchBudget)
    }

    public init(maxBodies: Int, gravity: SIMD3<Float> = [0, -9.81, 0],
                scheduling: PhysicsScheduling, workerProfile: PhysicsWorkerProfile?,
                scratchBudget: PhysicsScratchBudget? = nil) throws {
        guard (1...256).contains(maxBodies), Self.valid(gravity, limit: 1000) else {
            throw PhysicsError.invalidInput
        }
        try scheduling.validate()
        reservation = try scratchBudget?.reserve()
        self.scheduling = scheduling
        self.workerProfile = workerProfile
        var result = Int32(AEGIS_PHYSICS_WORLD_CREATE_FAILED)
        guard let world = aegis_physics_create(UInt32(maxBodies), Self.vector(gravity), &result) else {
            if result == AEGIS_PHYSICS_WORLD_CREATE_CAPACITY_REACHED {
                throw PhysicsError.capacityReached
            }
            throw PhysicsError.simulationFailed
        }
        native = world
        if workerProfile == nil, case let .adaptive(_, threshold) = scheduling, maxBodies >= threshold {
            aegis_physics_configure_workers(world, UInt32(scheduling.currentLimit))
        }
        maximumBodies = maxBodies
        self.gravity = gravity
    }

    /// Lifetime high-water mark of simultaneous Jolt scratch use including alignment and any funded extension.
    /// Excludes body, shape, job, heap and Swift allocations. Clones start their own counter.
    public var peakScratchBytes: Int {
        lock.lock()
        defer { lock.unlock() }
        return Int(aegis_physics_scratch_peak(native))
    }

    deinit { aegis_physics_destroy(native) }

    /// Cooks a stationary, single-sided triangle surface. Counterclockwise winding faces outward.
    /// Supply local positions in metres and three zero-based indices per triangle.
    public func createStaticMesh(position: SIMD3<Float>, vertices: [SIMD3<Float>], indices: [UInt32],
                                 rotation: SIMD4<Float> = [0, 0, 0, 1],
                                 surface: PhysicsSurface = PhysicsSurface()) throws -> PhysicsBody {
        try replaceStaticMesh(nil, position: position, vertices: vertices, indices: indices,
                              rotation: rotation, surface: surface)
    }

    func replaceStaticMesh(_ old: PhysicsBody?, position: SIMD3<Float>, vertices: [SIMD3<Float>],
                           indices: [UInt32], rotation: SIMD4<Float>, surface: PhysicsSurface) throws -> PhysicsBody {
        guard (3...2048).contains(vertices.count), (3...12288).contains(indices.count),
              indices.count.isMultiple(of: 3) else { throw PhysicsError.invalidInput }
        // Refuse malformed topology before converting vertex arrays or asking
        // the native world to reserve cooking capacity.
        for offset in stride(from: 0, to: indices.count, by: 3) {
            let a = indices[offset], b = indices[offset + 1], c = indices[offset + 2]
            guard a < UInt32(vertices.count), b < UInt32(vertices.count), c < UInt32(vertices.count),
                  a != b, b != c, a != c else { throw PhysicsError.invalidInput }
        }
        return try cook(position, vertices, indices, rotation, 1, surface, replacing: old)
    }

    /// Cooks a dynamic hull from 4...128 local positions. Mass is in kilograms.
    public func createConvexHull(position: SIMD3<Float>, points: [SIMD3<Float>], mass: Float = 1,
                                 rotation: SIMD4<Float> = [0, 0, 0, 1],
                                 surface: PhysicsSurface = PhysicsSurface()) throws -> PhysicsBody {
        guard (4...128).contains(points.count) else { throw PhysicsError.invalidInput }
        return try cook(position, points, [], rotation, mass, surface)
    }

    private func cook(_ position: SIMD3<Float>, _ vertices: [SIMD3<Float>], _ indices: [UInt32],
                      _ rotation: SIMD4<Float>, _ mass: Float, _ surface: PhysicsSurface,
                      replacing old: PhysicsBody? = nil) throws -> PhysicsBody {
        lock.lock()
        defer { lock.unlock() }
        guard !failed else { throw PhysicsError.simulationFailed }
        guard Self.valid(position, limit: 100_000), Self.valid(rotation),
              (0.001...100_000).contains(mass), (0...1).contains(surface.friction),
              (0...1).contains(surface.restitution),
              vertices.allSatisfy({ Self.valid($0, limit: 1000) }) else { throw PhysicsError.invalidInput }
        guard records.count < maximumBodies else { throw PhysicsError.capacityReached }
        if let old {
            _ = try find(old)
            guard seated[old] == nil else { throw PhysicsError.invalidInput }
        }
        let dynamic = indices.isEmpty
        let orientation = AegisPhysicsQuaternion(x: rotation.x, y: rotation.y, z: rotation.z, w: rotation.w)
        let points = vertices.map(Self.vector)
        var capacity: Int32 = 0
        let id = indices.withUnsafeBufferPointer { buffer in
            aegis_physics_try_add_geometry(native, Self.vector(position), orientation, points, UInt32(points.count),
                                           dynamic ? nil : buffer.baseAddress, UInt32(buffer.count), dynamic ? 1 : 0,
                                           mass, surface.friction, surface.restitution, &capacity)
        }
        guard id != 0 else {
            throw capacity != 0 ? PhysicsError.capacityReached : PhysicsError.invalidInput
        }
        if let old {
            guard aegis_physics_remove(native, old.generation) != 0 else {
                if aegis_physics_remove(native, id) == 0 { failed = true }
                throw PhysicsError.simulationFailed
            }
            records.removeValue(forKey: old.generation)
        }
        records[id] = Record(native: id, motion: dynamic ? .dynamic : .stationary)
        return PhysicsBody(world: identity, generation: id)
    }

    /// Creates a sphere with a radius between 0.05 and 1,000 metres.
    public func createSphere(position: SIMD3<Float>, radius: Float, motion: PhysicsMotion,
                             mass: Float = 1, surface: PhysicsSurface = PhysicsSurface()) throws -> PhysicsBody {
        try createPrimitive(position: position, motion: motion, mass: mass, surface: surface,
                            validGeometry: Self.validRadius(radius)) { kind in
            aegis_physics_add_sphere(native, Self.vector(position), radius, kind, mass,
                                     surface.friction, surface.restitution)
        }
    }

    public func createBox(position: SIMD3<Float>, halfExtent: SIMD3<Float>,
                          motion: PhysicsMotion, mass: Float = 1,
                          rotation: SIMD4<Float> = [0, 0, 0, 1]) throws -> PhysicsBody {
        try createBox(position: position, halfExtent: halfExtent, motion: motion, mass: mass,
                      rotation: rotation, surface: PhysicsSurface())
    }

    public func createBox(position: SIMD3<Float>, halfExtent: SIMD3<Float>,
                          motion: PhysicsMotion, mass: Float = 1,
                          rotation: SIMD4<Float> = [0, 0, 0, 1],
                          surface: PhysicsSurface) throws -> PhysicsBody {
        try createPrimitive(position: position, motion: motion, mass: mass, surface: surface,
                            validGeometry: Self.validExtent(halfExtent) && Self.valid(rotation)) { kind in
            aegis_physics_add_box_with_surface(native, Self.vector(position), Self.vector(halfExtent),
                Self.quaternion(rotation), kind, mass, surface.friction, surface.restitution)
        }
    }

    /// Rebuild an unconstrained dynamic box in a fresh world with its authored geometry.
    public func createDynamicBox(restoring state: BodyMotion, halfExtent: SIMD3<Float>, mass: Float,
                                 surface: PhysicsSurface = PhysicsSurface()) throws -> PhysicsBody {
        let pose = state.transform
        return try createPrimitive(position: pose.position, motion: .dynamic, mass: mass, surface: surface,
                                   validGeometry: Self.validExtent(halfExtent)) { _ in
            aegis_physics_add_moving_box(native, Self.vector(pose.position), Self.vector(halfExtent),
                Self.quaternion(pose.rotation), mass, surface.friction, surface.restitution,
                Self.vector(state.linearVelocity), Self.vector(state.angularVelocity))
        }
    }

    public static let maximumCompoundParts = Int(AEGIS_PHYSICS_MAX_COMPOUND_PARTS)

    /// One body and surface for 2...maximumCompoundParts immutable children.
    /// Position is the authored origin. Jolt derives the center of mass from
    /// child volumes, counting overlaps once per child.
    public func createCompound(position: SIMD3<Float>, parts: [PhysicsCompoundPart],
                               motion: PhysicsMotion, mass: Float = 1,
                               rotation: SIMD4<Float> = [0, 0, 0, 1],
                               surface: PhysicsSurface = PhysicsSurface()) throws -> PhysicsBody {
        try createPrimitive(position: position, motion: motion, mass: mass, surface: surface,
                            validGeometry: Self.valid(rotation) && (2...Self.maximumCompoundParts).contains(parts.count)
                                && parts.allSatisfy(Self.validPart)) { kind in
            let children = parts.map { part -> AegisCompoundPart in
                switch part {
                case let .box(offset, extent, orientation):
                    return AegisCompoundPart(kind: Int32(AEGIS_PART_BOX), offset: Self.vector(offset),
                        half_extent: Self.vector(extent), rotation: Self.quaternion(orientation), radius: 0)
                case let .sphere(offset, radius):
                    return AegisCompoundPart(kind: Int32(AEGIS_PART_SPHERE), offset: Self.vector(offset),
                        half_extent: Self.vector(.zero), rotation: Self.quaternion([0, 0, 0, 1]), radius: radius)
                }
            }
            return children.withUnsafeBufferPointer { buffer in
                aegis_physics_add_compound(native, Self.vector(position), Self.quaternion(rotation),
                    buffer.baseAddress, UInt32(buffer.count), kind, mass, surface.friction, surface.restitution)
            }
        }
    }

    private static func validPart(_ part: PhysicsCompoundPart) -> Bool {
        switch part {
        case let .box(offset, extent, rotation):
            return valid(offset, limit: 1_000) && validExtent(extent) && valid(rotation)
        case let .sphere(offset, radius):
            return valid(offset, limit: 1_000) && validRadius(radius)
        }
    }

    private static func validExtent(_ h: SIMD3<Float>) -> Bool {
        valid(h, limit: 1_000) && h.x >= 0.05 && h.y >= 0.05 && h.z >= 0.05
    }

    private static func validRadius(_ radius: Float) -> Bool {
        radius.isFinite && (0.05...1_000).contains(radius)
    }

    private static func quaternion(_ q: SIMD4<Float>) -> AegisPhysicsQuaternion {
        AegisPhysicsQuaternion(x: q.x, y: q.y, z: q.z, w: q.w)
    }

    private func createPrimitive(position: SIMD3<Float>, motion: PhysicsMotion, mass: Float,
                                 surface: PhysicsSurface, validGeometry: @autoclosure () -> Bool,
                                 add: (Int32) -> UInt64) throws -> PhysicsBody {
        lock.lock()
        defer { lock.unlock() }
        guard !failed else { throw PhysicsError.simulationFailed }
        guard Self.valid(position, limit: 100_000), validGeometry(),
              mass.isFinite, (0.001...100_000).contains(mass),
              surface.friction.isFinite, (0...1).contains(surface.friction),
              surface.restitution.isFinite, (0...1).contains(surface.restitution) else {
            throw PhysicsError.invalidInput
        }
        guard records.count < maximumBodies else { throw PhysicsError.capacityReached }
        let kind: Int32
        switch motion {
        case .stationary: kind = 0
        case .dynamic: kind = 1
        case .kinematic: kind = 2
        case .queryOnly: kind = 3
        }
        let id = add(kind)
        guard id != 0 else { throw PhysicsError.capacityReached }
        records[id] = Record(native: id, motion: motion)
        return PhysicsBody(world: identity, generation: id)
    }

    private init(native: OpaquePointer, maximumBodies: Int, gravity: SIMD3<Float>,
                 scheduling: PhysicsScheduling, workerProfile: PhysicsWorkerProfile?,
                 reservation: PhysicsScratchBudget.Reservation?) {
        self.native = native
        self.scheduling = scheduling
        self.workerProfile = workerProfile
        self.reservation = reservation
        if workerProfile == nil, case let .adaptive(_, threshold) = scheduling, maximumBodies >= threshold {
            aegis_physics_configure_workers(native, UInt32(scheduling.currentLimit))
        }
        self.maximumBodies = maximumBodies
        self.gravity = gravity
    }

    /// Creates an independent physics system including Jolt's contact and motion state.
    /// The mapping contains replacement handles belonging to the new world.
    public func clone() throws -> (world: PhysicsWorld, bodies: [PhysicsBody: PhysicsBody]) {
        lock.lock()
        defer { lock.unlock() }
        guard !failed else { throw PhysicsError.simulationFailed }
        guard characterRecords.isEmpty, seated.isEmpty else { throw PhysicsError.charactersCannotBeCloned }
        try admitSolver()
        let cloneReservation = try reservation?.duplicate()
        let keys = records.keys.sorted()
        let old = keys.map { records[$0]!.native }
        var new = [UInt64](repeating: 0, count: keys.count)
        var result = Int32(AEGIS_PHYSICS_WORLD_CREATE_FAILED)
        guard let copy = old.withUnsafeBufferPointer({ oldPtr in
            new.withUnsafeMutableBufferPointer { newPtr in
                aegis_physics_clone(native, oldPtr.baseAddress, newPtr.baseAddress, UInt32(keys.count), &result)
            }
        }) else {
            if result == AEGIS_PHYSICS_WORLD_CREATE_CAPACITY_REACHED {
                throw PhysicsError.capacityReached
            }
            throw PhysicsError.simulationFailed
        }
        let clone = PhysicsWorld(native: copy, maximumBodies: maximumBodies, gravity: gravity,
                                 scheduling: scheduling, workerProfile: workerProfile, reservation: cloneReservation)
        var mapping: [PhysicsBody: PhysicsBody] = [:]
        for (index, key) in keys.enumerated() {
            clone.records[new[index]] = Record(native: new[index], motion: records[key]!.motion)
            mapping[PhysicsBody(world: identity, generation: key)] =
                PhysicsBody(world: clone.identity, generation: new[index])
        }
        if hasSpillArena { try clone.reserveScratchOverflow() }
        try clone.setScratchWorkingLimit(bytes: scratchWorkingBytes)
        return (clone, mapping)
    }

    /// Creates a bounded virtual capsule controller in a gravity-aligned world.
    /// Position is the capsule's feet; each world supports at most 16 controllers.
    public func createCapsuleCharacter(feet: SIMD3<Float>, radius: Float,
                                       cylinderHalfHeight: Float, maxSlopeDegrees: Float = 45,
                                       stepHeight: Float = 0.3) throws -> PhysicsCharacter {
        lock.lock()
        defer { lock.unlock() }
        guard !failed else { throw PhysicsError.simulationFailed }
        guard Self.valid(feet, limit: 100_000), radius.isFinite, (0.15...0.8).contains(radius),
              cylinderHalfHeight.isFinite, (0.1...1.2).contains(cylinderHalfHeight),
              maxSlopeDegrees.isFinite, (0...60).contains(maxSlopeDegrees),
              stepHeight.isFinite, (0...0.8).contains(stepHeight),
              abs(gravity.x) <= 1.0e-4, abs(gravity.z) <= 1.0e-4, gravity.y <= 1.0e-4 else {
            throw PhysicsError.invalidInput
        }
        guard characterRecords.count + seated.count < Self.maximumCharacters,
              nextCharacterGeneration < .max else { throw PhysicsError.capacityReached }
        let id = aegis_physics_add_capsule_character(native, Self.vector(feet), radius,
            cylinderHalfHeight, maxSlopeDegrees, stepHeight)
        guard id != 0 else { throw PhysicsError.capacityReached }
        nextCharacterGeneration += 1
        characterRecords[nextCharacterGeneration] = CharacterRecord(native: id, radius: radius,
            halfHeight: cylinderHalfHeight, slope: maxSlopeDegrees, step: stepHeight, snap: max(0.08, stepHeight))
        return PhysicsCharacter(world: identity, generation: nextCharacterGeneration)
    }

    /// Advances the character through one bounded fixed step. Horizontal velocity is relative to
    /// the supporting ground; its velocity is added while supported. Jump speed is a one-step
    /// request and has an effect only on walkable ground.
    /// An overloaded starting query throws capacityReached before mutation. Reduce
    /// local collision detail before retry. Overflow during movement invalidates
    /// the world with simulationFailed. Restore from a known-good world in that case.
    public func moveCharacter(_ character: PhysicsCharacter, horizontalVelocity: SIMD3<Float>,
                              headingRadians: Float, jumpSpeed: Float = 0,
                              seconds: Float) throws {
        try moveCharacter(character, horizontalVelocity: horizontalVelocity, headingRadians: headingRadians,
                          jumpSpeed: jumpSpeed, seconds: seconds, scratchBudgetBytes: Self.characterMoveScratchBoundBytes)
    }

    /// Refuse an insufficient grant before changing heading, consuming a jump
    /// or transferring an impulse to a body. The world reservation is unchanged.
    public func moveCharacter(_ character: PhysicsCharacter, horizontalVelocity: SIMD3<Float>,
                              headingRadians: Float, jumpSpeed: Float = 0,
                              seconds: Float, scratchBudgetBytes: Int) throws {
        lock.lock()
        defer { lock.unlock() }
        try moveCharacterLocked(character, horizontalVelocity: horizontalVelocity, headingRadians: headingRadians,
                                jumpSpeed: jumpSpeed, seconds: seconds, scratchBudgetBytes: scratchBudgetBytes,
                                requiredBytes: Self.characterMoveScratchBoundBytes)
    }

    /// Advance one capsule and the entire rigid world once under the same lock.
    /// A capacity refusal consumes neither operation. A successful tick can cross
    /// the working watermark, in which case restore it before the next tick.
    /// Do not call step again for this tick. Rebuild on simulationFailed.
    public func step(seconds: Float, moving character: PhysicsCharacter, horizontalVelocity: SIMD3<Float>,
                     headingRadians: Float, jumpSpeed: Float = 0,
                     scratchBudgetBytes: Int = PhysicsWorld.characterStepScratchBoundBytes) throws {
        try step(seconds: seconds, moving: character, horizontalVelocity: horizontalVelocity,
                 headingRadians: headingRadians, jumpSpeed: jumpSpeed, sharedWorkerLimit: .max,
                 scratchBudgetBytes: scratchBudgetBytes)
    }

    /// Apply the shared helper ceiling to the rigid phase of this combined tick.
    /// Zero permits serial execution. Return the admitted helper count under the step lock.
    @discardableResult
    public func step(seconds: Float, moving character: PhysicsCharacter, horizontalVelocity: SIMD3<Float>,
                     headingRadians: Float, jumpSpeed: Float = 0, sharedWorkerLimit: Int,
                     scratchBudgetBytes: Int) throws -> Int {
        let workerLimit = try admittedWorkerLimit(sharedWorkerLimit)
        lock.lock()
        defer { lock.unlock() }
        try moveCharacterLocked(character, horizontalVelocity: horizontalVelocity, headingRadians: headingRadians,
                                jumpSpeed: jumpSpeed, seconds: seconds, scratchBudgetBytes: scratchBudgetBytes,
                                requiredBytes: Self.characterStepScratchBoundBytes)
        // The grant covered both phases. Checking the watermark again after
        // transferring impulses could turn a partial tick into a retry.
        try advanceRigidLocked(seconds: seconds, workerLimit: workerLimit)
        return selectedWorkers
    }

    /// Move one to maximumCharacters distinct capsules in creation order,
    /// then advance the whole rigid world once. Omitted capsules are not moved.
    /// Retry capacityReached only after correcting the grant or contact load.
    /// A failure after movement begins requires rebuilding the world.
    public func step(seconds: Float, moving inputs: [PhysicsCharacterInput],
                     scratchBudgetBytes: Int = PhysicsWorld.characterStepScratchBoundBytes) throws {
        try step(seconds: seconds, moving: inputs, sharedWorkerLimit: .max, scratchBudgetBytes: scratchBudgetBytes)
    }

    /// Validate the shared grant before moving any capsule. A negative limit is invalid.
    /// Return the number of helpers admitted for the single rigid update.
    @discardableResult
    public func step(seconds: Float, moving inputs: [PhysicsCharacterInput],
                     sharedWorkerLimit: Int, scratchBudgetBytes: Int) throws -> Int {
        guard (1...Self.maximumCharacters).contains(inputs.count),
              seconds.isFinite, seconds > 0, seconds <= 0.05, scratchBudgetBytes >= 0 else {
            throw PhysicsError.invalidInput
        }
        let workerLimit = try admittedWorkerLimit(sharedWorkerLimit)
        lock.lock()
        defer { lock.unlock() }
        try withUnsafeTemporaryAllocation(of: AegisCharacterMove.self, capacity: inputs.count) { moves in
            for (i, input) in inputs.enumerated() {
                let record = try find(input.character)
                moves.initializeElement(at: i, to: AegisCharacterMove(
                    character: record.native, horizontal_velocity: Self.vector(input.horizontalVelocity),
                    heading_radians: input.headingRadians, jump_speed: input.jumpSpeed))
            }
            guard scratchBudgetBytes >= Self.characterStepScratchBoundBytes else { throw PhysicsError.capacityReached }
            try admitSolver()
            // A returning driver retains its public generation across native replacement.
            let result = withUnsafeTemporaryAllocation(of: UInt64.self, capacity: inputs.count) { keys in
                for (i, input) in inputs.enumerated() {
                    keys.initializeElement(at: i, to: input.character.generation)
                }
                return aegis_physics_try_move_characters_with_order(native, moves.baseAddress, keys.baseAddress,
                                                                   UInt32(inputs.count), seconds)
            }
            guard result != AEGIS_CHARACTER_MOVE_INVALID else { throw PhysicsError.invalidInput }
            try checkCharacterMove(result)
        }
        try advanceRigidLocked(seconds: seconds, workerLimit: workerLimit)
        return selectedWorkers
    }

    private func moveCharacterLocked(_ character: PhysicsCharacter, horizontalVelocity: SIMD3<Float>,
                                     headingRadians: Float, jumpSpeed: Float, seconds: Float,
                                     scratchBudgetBytes: Int, requiredBytes: Int) throws {
        guard Self.valid(horizontalVelocity, limit: 100), abs(horizontalVelocity.y) <= 1.0e-4,
              headingRadians.isFinite, abs(headingRadians) <= 100_000,
              jumpSpeed.isFinite, (0...20).contains(jumpSpeed),
              seconds.isFinite, seconds > 0, seconds <= 0.05, scratchBudgetBytes >= 0 else {
            throw PhysicsError.invalidInput
        }
        let record = try find(character)
        guard scratchBudgetBytes >= requiredBytes else { throw PhysicsError.capacityReached }
        try admitSolver()
        let result = aegis_physics_try_move_character(native, record.native, Self.vector(horizontalVelocity),
                                                      headingRadians, jumpSpeed, seconds)
        try checkCharacterMove(result)
    }

    private func checkCharacterMove(_ result: Int32) throws {
        switch Int(result) {
        case AEGIS_CHARACTER_MOVE_OK: return
        case AEGIS_CHARACTER_MOVE_CONTACT_LIMIT: throw PhysicsError.capacityReached
        case AEGIS_CHARACTER_MOVE_WORLD_FAILED:
            failed = true
            throw PhysicsError.simulationFailed
        default: throw PhysicsError.simulationFailed
        }
    }

    public func characterState(of character: PhysicsCharacter) throws -> PhysicsCharacterState {
        lock.lock()
        defer { lock.unlock() }
        let record = try find(character)
        var value = AegisPhysicsCharacterState()
        guard aegis_physics_character_state(native, record.native, &value) != 0,
              let ground = PhysicsCharacterGroundState(rawValue: value.ground_state) else {
            throw PhysicsError.simulationFailed
        }
        return PhysicsCharacterState(
            transform: PhysicsTransform(
                position: [value.transform.position.x, value.transform.position.y, value.transform.position.z],
                rotation: [value.transform.rotation.x, value.transform.rotation.y,
                           value.transform.rotation.z, value.transform.rotation.w]),
            velocity: [value.velocity.x, value.velocity.y, value.velocity.z],
            groundNormal: [value.ground_normal.x, value.ground_normal.y, value.ground_normal.z],
            groundState: ground)
    }

    /// Sets maximum downward floor adhesion in metres. Zero disables floor snapping.
    /// Defaults to the greater of 0.08 metres and the configured step height.
    public func setCharacterFloorSnap(_ distance: Float, for character: PhysicsCharacter) throws {
        lock.lock()
        defer { lock.unlock() }
        guard distance.isFinite, (0...0.8).contains(distance) else { throw PhysicsError.invalidInput }
        let record = try find(character)
        guard aegis_physics_character_floor_snap(native, record.native, distance) != 0 else {
            throw PhysicsError.simulationFailed
        }
        characterRecords[character.generation]?.snap = distance
    }

    public func removeCharacter(_ character: PhysicsCharacter) throws {
        lock.lock()
        defer { lock.unlock() }
        let record = try find(character)
        guard aegis_physics_remove_character(native, record.native) != 0 else {
            throw PhysicsError.simulationFailed
        }
        characterRecords.removeValue(forKey: character.generation)
    }

    public func moveKinematic(_ body: PhysicsBody, to position: SIMD3<Float>, seconds: Float) throws {
        lock.lock()
        defer { lock.unlock() }
        guard Self.valid(position, limit: 100_000), seconds.isFinite, seconds > 0, seconds <= 0.05
        else { throw PhysicsError.invalidInput }
        let record = try find(body)
        guard record.motion == .kinematic || record.motion == .queryOnly else { throw PhysicsError.invalidInput }
        guard aegis_physics_move_kinematic(native, record.native, Self.vector(position), seconds) != 0
        else { throw PhysicsError.invalidInput }
    }

    /// Sweeps a kinematic box through a translation against dynamic bodies.
    /// The query keeps its current orientation and ignores stationary and kinematic bodies.
    public func castDynamic(_ body: PhysicsBody, displacement: SIMD3<Float>) throws -> PhysicsHit? {
        lock.lock()
        defer { lock.unlock() }
        guard Self.valid(displacement, limit: 1_000) else { throw PhysicsError.invalidInput }
        let record = try find(body)
        guard record.motion == .kinematic || record.motion == .queryOnly else { throw PhysicsError.invalidInput }
        var result = AegisPhysicsHit()
        guard aegis_physics_cast_dynamic(native, record.native, Self.vector(displacement), &result) != 0
        else { throw PhysicsError.simulationFailed }
        guard result.body != 0 else { return nil }
        guard records[result.body] != nil else {
            throw PhysicsError.simulationFailed
        }
        return PhysicsHit(body: PhysicsBody(world: identity, generation: result.body),
                          fraction: result.fraction, normal: [result.normal.x, result.normal.y, result.normal.z])
    }

    /// Finds the deepest current overlap with a dynamic body. This is a query
    /// only; callers must collision-check any correction before applying it.
    public func overlapDynamic(_ body: PhysicsBody) throws -> PhysicsOverlap? {
        lock.lock()
        defer { lock.unlock() }
        let record = try find(body)
        guard record.motion == .kinematic || record.motion == .queryOnly else { throw PhysicsError.invalidInput }
        var result = AegisPhysicsOverlap()
        guard aegis_physics_overlap_dynamic(native, record.native, &result) != 0 else {
            throw PhysicsError.simulationFailed
        }
        guard result.body != 0 else { return nil }
        guard records[result.body] != nil else {
            throw PhysicsError.simulationFailed
        }
        return PhysicsOverlap(body: PhysicsBody(world: identity, generation: result.body),
                              depth: result.depth,
                              normal: [result.normal.x, result.normal.y, result.normal.z])
    }

    /// Test a standing capsule against solid rigid bodies. Allows 0.1 mm contact tolerance.
    /// Callers own virtual character spacing and walkable-ground checks.
    public func isCapsuleClear(feet: SIMD3<Float>, radius: Float, cylinderHalfHeight: Float) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !failed else { throw PhysicsError.simulationFailed }
        guard Self.valid(feet, limit: 100_000), (0.15...0.8).contains(radius),
              (0.1...1.2).contains(cylinderHalfHeight) else { throw PhysicsError.invalidInput }
        let result = aegis_physics_capsule_clear(native, Self.vector(feet), radius, cylinderHalfHeight)
        guard result >= 0 else { throw PhysicsError.simulationFailed }
        return result == 1
    }

    public func remove(_ body: PhysicsBody) throws {
        lock.lock()
        defer { lock.unlock() }
        let record = try find(body)
        guard seated[body] == nil else { throw PhysicsError.invalidInput }
        guard aegis_physics_remove(native, record.native) != 0 else { throw PhysicsError.simulationFailed }
        records.removeValue(forKey: body.generation)
    }

    public func applyImpulse(_ impulse: SIMD3<Float>, to body: PhysicsBody) throws {
        lock.lock()
        defer { lock.unlock() }
        try applyImpulseLocked(impulse, to: body)
    }

    private func applyImpulseLocked(_ impulse: SIMD3<Float>, to body: PhysicsBody) throws {
        guard Self.valid(impulse, limit: 100_000) else { throw PhysicsError.invalidInput }
        let record = try find(body)
        guard record.motion == .dynamic else { throw PhysicsError.requiresDynamicBody }
        guard aegis_physics_impulse(native, record.native, Self.vector(impulse)) != 0 else {
            throw PhysicsError.simulationFailed
        }
    }

    func requireDynamic(_ body: PhysicsBody) throws {
        lock.lock()
        defer { lock.unlock() }
        guard try find(body).motion == .dynamic else { throw PhysicsError.requiresDynamicBody }
    }

    /// Returns the velocity at a world-space point, including rotation, in metres per second.
    public func velocity(at point: SIMD3<Float>, of body: PhysicsBody) throws -> SIMD3<Float> {
        lock.lock()
        defer { lock.unlock() }
        guard Self.valid(point, limit: 100_000) else { throw PhysicsError.invalidInput }
        let record = try find(body)
        var result = AegisPhysicsVector()
        guard aegis_physics_point_velocity(native, record.native, Self.vector(point), &result) != 0 else {
            throw PhysicsError.simulationFailed
        }
        return [result.x, result.y, result.z]
    }

    /// Applies a bounded world-space impulse at a world-space point, including angular response.
    public func applyImpulse(_ impulse: SIMD3<Float>, at point: SIMD3<Float>, to body: PhysicsBody) throws {
        lock.lock()
        defer { lock.unlock() }
        guard Self.valid(impulse, limit: 100_000), Self.valid(point, limit: 100_000) else {
            throw PhysicsError.invalidInput
        }
        let record = try find(body)
        guard record.motion == .dynamic else { throw PhysicsError.requiresDynamicBody }
        guard aegis_physics_impulse_at(native, record.native, Self.vector(impulse), Self.vector(point)) != 0 else {
            throw PhysicsError.simulationFailed
        }
    }

    typealias PointImpulse = (point: SIMD3<Float>, impulse: SIMD3<Float>)
    typealias ImpulseGroup = (body: PhysicsBody, contacts: [PointImpulse])

    package func applyPointImpulses(_ batch: [(point: SIMD3<Float>, impulse: SIMD3<Float>)],
                                    to body: PhysicsBody) throws {
        try applyImpulseGroups([(body, batch)])
    }

    func applyImpulseGroups(_ batches: [ImpulseGroup]) throws {
        lock.lock()
        defer { lock.unlock() }
        try applyImpulseGroupsLocked(batches)
    }

    func stepVehicles(seconds: Float, groups: [ImpulseGroup], sharedWorkerLimit: Int,
                      scratchBudgetBytes: Int) throws -> Int {
        let limit = try admittedWorkerLimit(sharedWorkerLimit)
        lock.lock()
        defer { lock.unlock() }
        try admitRigidLocked(seconds: seconds, scratchBudgetBytes: scratchBudgetBytes)
        try applyImpulseGroupsLocked(groups)
        try advanceRigidLocked(seconds: seconds, workerLimit: limit)
        return selectedWorkers
    }

    private func applyImpulseGroupsLocked(_ batches: [ImpulseGroup]) throws {
        guard !batches.isEmpty, batches.count <= Int(AEGIS_PHYSICS_MAX_VEHICLE_BATCH) else {
            throw PhysicsError.invalidInput
        }
        var groups = [AegisPhysicsImpulseGroup]()
        var impulses = [AegisPhysicsVector]()
        var points = [AegisPhysicsVector]()
        groups.reserveCapacity(batches.count)
        impulses.reserveCapacity(batches.count * 4)
        points.reserveCapacity(batches.count * 4)
        for (body, batch) in batches {
            guard batch.count <= 4 else { throw PhysicsError.invalidInput }
            let record = try find(body)
            guard record.motion == .dynamic else { throw PhysicsError.requiresDynamicBody }
            groups.append(.init(body: record.native, count: UInt32(batch.count)))
            for (point, impulse) in batch {
                guard Self.valid(point, limit: 100_000), Self.valid(impulse, limit: 100_000)
                else { throw PhysicsError.invalidInput }
                impulses.append(Self.vector(impulse))
                points.append(Self.vector(point))
            }
        }
        let ok = groups.withUnsafeBufferPointer { groupBuffer in
            impulses.withUnsafeBufferPointer { impulseBuffer in
                points.withUnsafeBufferPointer { pointBuffer in
                    aegis_physics_impulse_groups(native, groupBuffer.baseAddress, UInt32(groups.count),
                        impulseBuffer.baseAddress, pointBuffer.baseAddress, UInt32(impulses.count))
                }
            }
        }
        guard ok != 0 else { throw PhysicsError.simulationFailed }
    }

    public func transform(of body: PhysicsBody) throws -> PhysicsTransform {
        lock.lock()
        defer { lock.unlock() }
        return try transformLocked(try find(body).native)
    }

    private func transformLocked(_ id: UInt64) throws -> PhysicsTransform {
        var value = AegisPhysicsTransform()
        guard aegis_physics_transform(native, id, &value) != 0 else {
            throw PhysicsError.simulationFailed
        }
        return PhysicsTransform(position: [value.position.x, value.position.y, value.position.z],
                                rotation: [value.rotation.x, value.rotation.y, value.rotation.z, value.rotation.w])
    }

    /// World-space center-of-mass velocity (m/s) and angular velocity (rad/s).
    /// Excludes contacts, constraints, sleeping state and solver caches.
    public struct BodyMotion: Equatable, Sendable {
        public let transform: PhysicsTransform
        public let linearVelocity: SIMD3<Float>
        public let angularVelocity: SIMD3<Float>

        init(transform: PhysicsTransform, linear: SIMD3<Float>, angular: SIMD3<Float>) throws {
            guard aegis_physics_valid_motion(PhysicsWorld.vector(transform.position),
                PhysicsWorld.quaternion(transform.rotation), PhysicsWorld.vector(linear), PhysicsWorld.vector(angular)) != 0
            else { throw PhysicsError.invalidInput }
            self.transform = transform
            linearVelocity = linear
            angularVelocity = angular
        }
    }

    public func bodyMotion(of body: PhysicsBody) throws -> BodyMotion {
        lock.lock()
        defer { lock.unlock() }
        let record = try find(body)
        guard record.motion == .dynamic else { throw PhysicsError.requiresDynamicBody }
        var v = AegisPhysicsVector(), w = AegisPhysicsVector()
        guard aegis_physics_velocities(native, record.native, &v, &w) != 0 else { throw PhysicsError.simulationFailed }
        return try BodyMotion(transform: transformLocked(record.native), linear: [v.x, v.y, v.z], angular: [w.x, w.y, w.z])
    }

    /// Runs one synchronous physics tick of at most 50 ms. Jolt may have partially
    /// advanced on an update error; the world is invalidated and must be recreated.
    /// Opt in once, before the first relevant update. Clones start without an observer.
    public func enableContactEvents(capacity: Int = 512) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !failed else { throw PhysicsError.simulationFailed }
        guard contactStorage.isEmpty, (1...4096).contains(capacity) else { throw PhysicsError.invalidInput }
        guard aegis_physics_start_contacts(native, UInt32(capacity)) != 0 else {
            throw PhysicsError.capacityReached
        }
        contactStorage = Array(repeating: AegisContact(), count: capacity)
    }

    /// Drain after stepping and dispatch game callbacks outside the solver locks.
    /// An overflow rejects the entire batch. Resynchronize any tracked overlap state.
    public func drainContactEvents() throws -> PhysicsContactBatch {
        lock.lock()
        defer { lock.unlock() }
        guard !failed else { throw PhysicsError.simulationFailed }
        guard !contactStorage.isEmpty else { throw PhysicsError.invalidInput }
        var discarded: UInt32 = 0
        let count = contactStorage.withUnsafeMutableBufferPointer {
            aegis_physics_drain_contacts(native, $0.baseAddress, UInt32($0.count), &discarded)
        }
        let events = contactStorage.prefix(Int(count)).map { raw in
            PhysicsContact(step: raw.step, phase: raw.phase == 0 ? .began : raw.phase == 1 ? .persisted : .ended,
                           first: PhysicsBody(world: identity, generation: raw.a),
                           second: PhysicsBody(world: identity, generation: raw.b),
                           firstSubshape: raw.subA, secondSubshape: raw.subB,
                           point: [raw.point.x, raw.point.y, raw.point.z],
                           normal: [raw.normal.x, raw.normal.y, raw.normal.z],
                           closingSpeed: raw.closingSpeed, penetration: raw.penetration, isSensor: raw.sensor != 0)
        }
        return PhysicsContactBatch(events: events, discardedCount: Int(discarded))
    }

    /// Extend the contiguous scratch stack from 16 to 32 MiB. Charges one additional
    /// process slot and the same shared budget as the primary arena until teardown.
    /// Exhausting the funded stack in flight remains fatal in Jolt.
    public func reserveScratchOverflow() throws {
        lock.lock()
        defer { lock.unlock() }
        guard !failed else { throw PhysicsError.simulationFailed }
        guard !hasSpillArena else { return }
        let charge = try reservation?.duplicate()
        guard aegis_physics_fund_reserve(native) != 0 else { throw PhysicsError.capacityReached }
        spillReservation = charge
        hasSpillArena = true
    }

    /// Peak aligned bytes in whole live blocks starting with the block crossing
    /// the primary watermark. Can reach 32 MiB when funded and is zero otherwise.
    public var peakOverflowBytes: Int {
        lock.lock()
        defer { lock.unlock() }
        return Int(aegis_physics_reserve_peak(native))
    }

    /// The arena above this watermark is reserved for finishing in-flight work.
    /// If the lifetime peak exceeds the grant, subsequent solver calls fail before
    /// mutation until the owner grants at least peakScratchBytes. Never replay
    /// the successful tick that used the reserve.
    public func setScratchWorkingLimit(bytes: Int) throws {
        lock.lock()
        defer { lock.unlock() }
        let capacity = Self.scratchAllocatorCapacityBytesPerWorld * (hasSpillArena ? 2 : 1)
        guard (1...capacity).contains(bytes) else {
            throw PhysicsError.invalidInput
        }
        aegis_physics_scratch_limit(native, UInt32(bytes))
        scratchWorkingBytes = bytes
    }

    public var needsScratchRecovery: Bool {
        lock.lock()
        defer { lock.unlock() }
        return Int(aegis_physics_scratch_peak(native)) > scratchWorkingBytes
    }

    private func admitSolver() throws {
        guard Int(aegis_physics_scratch_peak(native)) <= scratchWorkingBytes else {
            throw PhysicsError.capacityReached
        }
    }

    /// Delivers a complete snapshot outside the world lock. Returns the number
    /// discarded on overflow, in which case no callbacks run.
    @discardableResult
    public func dispatchContactEvents(_ receive: (PhysicsContact) -> Void) throws -> Int {
        let batch = try drainContactEvents()
        for event in batch.events { receive(event) }
        return batch.discardedCount
    }

    public func step(seconds: Float) throws {
        try step(seconds: seconds, workerLimit: scheduling.currentLimit)
    }

    /// Require a hard per-tick scratch grant before consuming an optional impulse.
    /// A smaller grant than rigidStepScratchBoundBytes refuses even the first tick.
    /// This does not change the world reservation or the recovery watermark.
    public func step(seconds: Float, scratchBudgetBytes: Int,
                     applyingImpulse impulse: (body: PhysicsBody, value: SIMD3<Float>)? = nil) throws {
        try step(seconds: seconds, workerLimit: scheduling.currentLimit, impulse: impulse,
                 scratchBudgetBytes: scratchBudgetBytes)
    }

    /// Apply a center-of-mass impulse and advance one admitted solver step under
    /// the same world lock. On capacity refusal no impulse or time is consumed.
    /// Retry only after restoring the scratch grant. A solver failure is terminal.
    public func step(seconds: Float, applyingImpulse impulse: SIMD3<Float>, to body: PhysicsBody) throws {
        try step(seconds: seconds, workerLimit: scheduling.currentLimit, impulse: (body, impulse))
    }

    /// The shared scheduler may narrow, never raise, the local CPU and power ceiling.
    /// The return value reports admitted helpers, not measured CPU participation.
    @discardableResult
    public func step(seconds: Float, sharedWorkerLimit: Int) throws -> Int {
        try step(seconds: seconds, sharedWorkerLimit: sharedWorkerLimit,
                 scratchBudgetBytes: Self.rigidStepScratchBoundBytes)
    }

    /// Apply the scheduler's worker ceiling and scratch grant in one admission.
    /// A refusal consumes neither the optional impulse nor a simulation tick.
    @discardableResult
    public func step(seconds: Float, sharedWorkerLimit: Int, scratchBudgetBytes: Int,
                     applyingImpulse impulse: (body: PhysicsBody, value: SIMD3<Float>)? = nil) throws -> Int {
        try step(seconds: seconds, workerLimit: admittedWorkerLimit(sharedWorkerLimit),
                 impulse: impulse, scratchBudgetBytes: scratchBudgetBytes)
    }

    private func admittedWorkerLimit(_ sharedWorkerLimit: Int) throws -> Int {
        guard sharedWorkerLimit >= 0 else { throw PhysicsError.invalidInput }
        return min(sharedWorkerLimit, scheduling.currentLimit)
    }

    func step(seconds: Float, workerLimit: Int) throws {
        try step(seconds: seconds, workerLimit: workerLimit, impulse: nil)
    }

    @discardableResult
    private func step(seconds: Float, workerLimit: Int, impulse: (PhysicsBody, SIMD3<Float>)?,
                      scratchBudgetBytes: Int = PhysicsWorld.rigidStepScratchBoundBytes) throws -> Int {
        lock.lock()
        defer { lock.unlock() }
        try admitRigidLocked(seconds: seconds, scratchBudgetBytes: scratchBudgetBytes)
        if let (body, value) = impulse {
            try applyImpulseLocked(value, to: body)
        }
        try advanceRigidLocked(seconds: seconds, workerLimit: workerLimit)
        return selectedWorkers
    }

    private func admitRigidLocked(seconds: Float, scratchBudgetBytes: Int) throws {
        guard !failed else { throw PhysicsError.simulationFailed }
        guard seconds.isFinite, seconds > 0, seconds <= 0.05, scratchBudgetBytes >= 0 else {
            throw PhysicsError.invalidInput
        }
        guard scratchBudgetBytes >= Self.rigidStepScratchBoundBytes else { throw PhysicsError.capacityReached }
        try admitSolver()
    }

    private func advanceRigidLocked(seconds: Float, workerLimit: Int) throws {
        let threshold: UInt32
        switch scheduling {
        case .serial: threshold = 1
        case .adaptive(_, let minimum): threshold = UInt32(minimum)
        }
        var used: UInt32 = 0
        let result: UInt32
        if let workerProfile {
            let ceiling: Int
            switch scheduling {
            case .serial: ceiling = 0
            case .adaptive(let maximum, _): ceiling = min(maximum, workerLimit)
            }
            let target = workerProfile.recommendedWorkers(ceiling: ceiling)
            result = aegis_physics_step_measured(native, seconds, UInt32(target), threshold, &used)
        } else {
            result = aegis_physics_step_adaptive(native, seconds, UInt32(clamping: workerLimit), threshold, &used)
        }
        guard result == 0 else {
            failed = true
            throw PhysicsError.simulationFailed
        }
        selectedWorkers = Int(used)
    }

    private func find(_ body: PhysicsBody) throws -> Record {
        guard !failed else { throw PhysicsError.simulationFailed }
        guard body.world == identity, let record = records[body.generation] else { throw PhysicsError.invalidBody }
        return record
    }
    private func find(_ character: PhysicsCharacter) throws -> CharacterRecord {
        guard !failed else { throw PhysicsError.simulationFailed }
        guard character.world == identity,
              let record = characterRecords[character.generation] else { throw PhysicsError.invalidCharacter }
        return record
    }
    private static func vector(_ value: SIMD3<Float>) -> AegisPhysicsVector {
        AegisPhysicsVector(x: value.x, y: value.y, z: value.z)
    }
    private static func valid(_ value: SIMD4<Float>) -> Bool {
        guard value.x.isFinite, value.y.isFinite, value.z.isFinite, value.w.isFinite else { return false }
        let lengthSquared = value.x * value.x + value.y * value.y + value.z * value.z + value.w * value.w
        return (0.998...1.002).contains(lengthSquared)
    }
    private static func valid(_ value: SIMD3<Float>, limit: Float) -> Bool {
        value.x.isFinite && value.y.isFinite && value.z.isFinite &&
        abs(value.x) <= limit && abs(value.y) <= limit && abs(value.z) <= limit
    }
}

/// Selects body motion categories for ray queries.
public struct PhysicsRayFilter: OptionSet, Sendable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }
    public static let stationary = Self(rawValue: 1)
    public static let dynamic = Self(rawValue: 2)
    public static let kinematic = Self(rawValue: 4)
    public static let queryOnly = Self(rawValue: 8)
    public static let all: Self = [.stationary, .dynamic, .kinematic, .queryOnly]
}

public struct PhysicsRayHit: Sendable {
    public let body: PhysicsBody
    public let fraction: Float
    public let distance: Float
    public let position: SIMD3<Float>
    public let normal: SIMD3<Float>
}

extension PhysicsWorld {
    /// Casts a finite segment, returning its nearest selected body. Units are metres.
    /// When starting inside a shape, distance is zero and normal opposes travel.
    /// Equal-distance hits have unspecified ordering. Virtual characters are excluded.
    public func raycast(from origin: SIMD3<Float>, displacement: SIMD3<Float>,
                        filter: PhysicsRayFilter = .all) throws -> PhysicsRayHit? {
        try raycast(from: origin, displacement: displacement, filter: filter, excluding: nil)
    }

    /// Excludes one live body in this world, such as the caller's own collider.
    public func raycast(from origin: SIMD3<Float>, displacement: SIMD3<Float>,
                        filter: PhysicsRayFilter = .all, excluding: PhysicsBody?) throws -> PhysicsRayHit? {
        lock.lock()
        defer { lock.unlock() }
        guard !failed else { throw PhysicsError.simulationFailed }
        guard Self.valid(origin, limit: 100_000), Self.valid(displacement, limit: 1_000),
              simd_length_squared(displacement) >= 1e-12,
              filter.rawValue != 0, filter.rawValue & ~UInt32(15) == 0 else { throw PhysicsError.invalidInput }
        var result = AegisPhysicsHit()
        let excluded = try excluding.map { try find($0).native } ?? 0
        guard aegis_physics_cast_ray_excluding(native, Self.vector(origin), Self.vector(displacement),
                                     filter.rawValue, excluded, &result) != 0 else {
            throw PhysicsError.simulationFailed
        }
        guard result.body != 0 else { return nil }
        guard records[result.body] != nil else {
            throw PhysicsError.simulationFailed
        }
        return PhysicsRayHit(body: PhysicsBody(world: identity, generation: result.body),
                             fraction: result.fraction, distance: simd_length(displacement) * result.fraction,
                             position: origin + displacement * result.fraction,
                             normal: [result.normal.x, result.normal.y, result.normal.z])
    }
}

/// A world-owned constraint handle. Connected bodies must outlive the joint.
public struct PhysicsJoint: Hashable, Sendable {
    fileprivate let world: UUID
    fileprivate let token: UInt64
}

extension PhysicsWorld {
    /// Connects two dynamic bodies using a shared world-space swing/twist frame.
    /// The caller owns body geometry and collision filtering. Bodies should not overlap.
    /// A capacity refusal leaves existing joints intact. Retry only after capacity is available.
    public func createJoint(_ a: PhysicsBody, _ b: PhysicsBody, anchor: SIMD3<Float>,
                            twistAxis: SIMD3<Float>, planeAxis: SIMD3<Float>,
                            swingRadians: Float, twistMinimum: Float, twistMaximum: Float) throws -> PhysicsJoint {
        lock.lock()
        defer { lock.unlock() }
        guard Self.valid(anchor, limit: 100_000),
              Self.valid(twistAxis, limit: 1), Self.valid(planeAxis, limit: 1),
              abs(simd_length_squared(twistAxis) - 1) <= 0.001,
              abs(simd_length_squared(planeAxis) - 1) <= 0.001,
              abs(simd_dot(twistAxis, planeAxis)) <= 0.001,
              swingRadians.isFinite, (0...Float.pi).contains(swingRadians),
              twistMinimum.isFinite, twistMaximum.isFinite,
              (-Float.pi...Float.pi).contains(twistMinimum),
              (-Float.pi...Float.pi).contains(twistMaximum),
              twistMinimum <= twistMaximum, a != b else { throw PhysicsError.invalidInput }
        let left = try find(a), right = try find(b)
        guard left.motion == .dynamic, right.motion == .dynamic else { throw PhysicsError.requiresDynamicBody }
        var capacity: Int32 = 0
        let token = aegis_physics_try_add_joint(native, left.native, right.native, Self.vector(anchor),
                                                Self.vector(twistAxis), Self.vector(planeAxis),
                                                swingRadians, twistMinimum, twistMaximum, &capacity)
        guard token != 0 else { throw capacity != 0 ? PhysicsError.capacityReached : PhysicsError.simulationFailed }
        return PhysicsJoint(world: identity, token: token)
    }

    public func remove(_ joint: PhysicsJoint) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !failed else { throw PhysicsError.simulationFailed }
        guard joint.world == identity,
              aegis_physics_remove_joint(native, joint.token) != 0 else { throw PhysicsError.invalidInput }
    }
}

/// Opaque self-collision group scoped to one world.
public struct PhysicsCollisionChain: Hashable, Sendable {
    fileprivate let world: UUID
    fileprivate let token: UInt32
}

extension PhysicsWorld {
    /// Suppress pairwise collision among a bounded group of dynamic bodies.
    /// The caller must own the simulation tick while creating or releasing the group.
    public func createCollisionChain(_ bodies: [PhysicsBody]) throws -> PhysicsCollisionChain {
        lock.lock()
        defer { lock.unlock() }
        guard !failed else { throw PhysicsError.simulationFailed }
        guard (2...64).contains(bodies.count), Set(bodies).count == bodies.count else {
            throw PhysicsError.invalidInput
        }
        let ids = try bodies.map { body -> UInt64 in
            let record = try find(body)
            guard record.motion == .dynamic else { throw PhysicsError.requiresDynamicBody }
            return record.native
        }
        var status: Int32 = 0
        let token = ids.withUnsafeBufferPointer {
            aegis_physics_try_make_chain(native, $0.baseAddress, UInt32($0.count), &status)
        }
        if status < 0 { failed = true }
        guard token != 0 else { throw status > 0 ? PhysicsError.capacityReached : PhysicsError.simulationFailed }
        return PhysicsCollisionChain(world: identity, token: token)
    }

    public func remove(_ chain: PhysicsCollisionChain) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !failed else { throw PhysicsError.simulationFailed }
        guard chain.world == identity else { throw PhysicsError.invalidInput }
        let result = aegis_physics_try_release_chain(native, chain.token)
        if result < 0 {
            failed = true
            throw PhysicsError.simulationFailed
        }
        guard result == 1 else { throw PhysicsError.invalidInput }
    }
}

extension PhysicsWorld {
    /// Returns the current driver, if any. An occupied chassis cannot be unloaded.
    public func driver(of chassis: PhysicsBody) throws -> PhysicsCharacter? {
        lock.lock()
        defer { lock.unlock() }
        _ = try find(chassis)
        return seated[chassis]?.driver
    }

    /// Capture the current admission for commands that may be queued. Body
    /// and character handles include the world identity. Rejected entry or
    /// exit attempts never invalidate the current lease.
    public func vehicleSeatLease(of chassis: PhysicsBody) throws -> VehicleSeatLease? {
        lock.lock()
        defer { lock.unlock() }
        _ = try find(chassis)
        guard let occupant = seated[chassis] else { return nil }
        return VehicleSeatLease(chassis: chassis, driver: occupant.driver, admission: occupant.admission)
    }

    /// Test the current standing capsule, parked chassis and entry path without
    /// changing ownership. This is advisory only. Entry always checks again.
    public func canEnterVehicle(_ chassis: PhysicsBody, character: PhysicsCharacter,
                                seatFeet: SIMD3<Float>, maximumDistance: Float) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return try entryRecord(chassis, character, seatFeet, maximumDistance) != nil
    }

    private func entryRecord(_ chassis: PhysicsBody, _ character: PhysicsCharacter,
                             _ seatFeet: SIMD3<Float>, _ maximumDistance: Float) throws -> CharacterRecord? {
        let body = try find(chassis)
        let record = try find(character)
        guard Self.valid(seatFeet, limit: 8), (0.01...8).contains(maximumDistance) else {
            throw PhysicsError.invalidInput
        }
        guard seated[chassis] == nil, let pose = try parkedPose(body) else { return nil }
        let inside = pose.position + simd_quatf(vector: pose.rotation).act(seatFeet)
        let outside = try feetLocked(record)
        let distance = simd_distance(inside, outside)
        guard distance >= 0.01, distance <= maximumDistance,
              try doorClear(body, record, outside: outside, inside: inside) else { return nil }
        return record
    }

    /// A local feet anchor in metres defines the inside end of a straight door path.
    /// Entry suspends the walking controller while reserving its slot and handle.
    public func enterVehicle(_ chassis: PhysicsBody, character: PhysicsCharacter,
                             seatFeet: SIMD3<Float>, maximumDistance: Float) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let record = try entryRecord(chassis, character, seatFeet, maximumDistance) else { return false }
        guard nextSeatAdmission != .max else { throw PhysicsError.capacityReached }
        var seat = VehicleSeat()
        guard seat.enter(), aegis_physics_remove_character(native, record.native) != 0 else {
            throw PhysicsError.simulationFailed
        }
        seated[chassis] = (character, seatFeet, record, seat, nextSeatAdmission)
        nextSeatAdmission += 1
        characterRecords.removeValue(forKey: character.generation)
        return true
    }

    /// First currently supported landing in world metres. Does not reserve
    /// it or alter the seat. Pass the same single offset to exitVehicle if a
    /// particular door must still be clear at the end of an animation.
    public func previewVehicleExit(_ chassis: PhysicsBody, character: PhysicsCharacter,
                                   offsets: [SIMD3<Float>], maximumDistance: Float) throws -> SIMD3<Float>? {
        lock.lock()
        defer { lock.unlock() }
        return try exitLanding(chassis, character, offsets, maximumDistance)?.feet
    }

    private func exitLanding(_ chassis: PhysicsBody, _ character: PhysicsCharacter,
                             _ offsets: [SIMD3<Float>], _ maximumDistance: Float) throws
        -> (feet: SIMD3<Float>, record: CharacterRecord)? {
        let body = try find(chassis)
        guard (0.01...8).contains(maximumDistance) else { throw PhysicsError.invalidInput }
        guard var occupant = seated[chassis], occupant.driver == character,
              let pose = try parkedPose(body) else { return nil }
        let rotation = simd_quatf(vector: pose.rotation)
        let inside = pose.position + rotation.act(occupant.anchor)
        let record = occupant.record
        guard let offset = try occupant.seat.exit(candidates: offsets, maximumDistance: maximumDistance,
            isClear: { offset in
                try doorClear(body, record, outside: inside + rotation.act(offset), inside: inside)
            }) else { return nil }
        let feet = inside + rotation.act(offset)
        return (feet, record)
    }

    /// Offsets are relative to the seated feet in chassis axes. First clear
    /// supported landing wins. On refusal the driver remains seated.
    public func exitVehicle(_ chassis: PhysicsBody, character: PhysicsCharacter,
                            offsets: [SIMD3<Float>], maximumDistance: Float) throws -> SIMD3<Float>? {
        lock.lock()
        defer { lock.unlock() }
        guard let landing = try exitLanding(chassis, character, offsets, maximumDistance) else { return nil }
        let feet = landing.feet
        var record = landing.record
        let id = aegis_physics_add_capsule_character(native, Self.vector(feet), record.radius,
            record.halfHeight, record.slope, record.step)
        guard id != 0 else { throw PhysicsError.capacityReached }
        guard aegis_physics_character_floor_snap(native, id, record.snap) != 0 else {
            if aegis_physics_remove_character(native, id) == 0 { failed = true }
            throw PhysicsError.simulationFailed
        }
        record.native = id
        characterRecords[character.generation] = record
        seated.removeValue(forKey: chassis)
        return feet
    }

    private func parkedPose(_ body: Record) throws -> PhysicsTransform? {
        guard body.motion == .dynamic else { throw PhysicsError.requiresDynamicBody }
        var linear = AegisPhysicsVector(), angular = AegisPhysicsVector()
        guard aegis_physics_velocities(native, body.native, &linear, &angular) != 0 else {
            throw PhysicsError.simulationFailed
        }
        guard simd_length(SIMD3(linear.x, linear.y, linear.z)) <= 0.05,
              simd_length(SIMD3(angular.x, angular.y, angular.z)) <= 0.05 else { return nil }
        return try transformLocked(body.native)
    }

    private func feetLocked(_ record: CharacterRecord) throws -> SIMD3<Float> {
        var state = AegisPhysicsCharacterState()
        guard aegis_physics_character_state(native, record.native, &state) != 0 else {
            throw PhysicsError.simulationFailed
        }
        let p = state.transform.position
        return [p.x, p.y, p.z]
    }

    private func doorClear(_ body: Record, _ record: CharacterRecord, outside: SIMD3<Float>,
                           inside: SIMD3<Float>) throws -> Bool {
        let delta = inside - outside
        guard Self.valid(inside, limit: 100_000), Self.valid(outside, limit: 100_000),
              (0.0001...64).contains(simd_length_squared(delta)) else { return false }
        // Require stationary ground at the exterior feet. Never snap across a gap.
        var hit = AegisPhysicsHit()
        guard aegis_physics_cast_ray(native, Self.vector(outside + [0, 0.05, 0]),
            Self.vector([0, -0.13, 0]), PhysicsRayFilter.stationary.rawValue, &hit) != 0 else {
            throw PhysicsError.simulationFailed
        }
        guard hit.body != 0, hit.fraction > 0, hit.normal.y >= max(0.999, cos(record.slope * .pi / 180))
        else { return false }
        // Virtual controllers aren't rigid bodies. Conservatively reject even
        // vertically separated peers whose horizontal projections overlap.
        let segment = SIMD2(delta.x, delta.z)
        for peer in characterRecords.values where peer.native != record.native {
            let p = try feetLocked(peer) - outside
            let point = SIMD2(p.x, p.z)
            let t = min(1, max(0, simd_dot(point, segment) / max(1e-12, simd_length_squared(segment))))
            guard simd_length(point - segment * t) > record.radius + peer.radius + 0.04 else { return false }
        }
        let result = aegis_physics_seat_path_clear(native, body.native, Self.vector(outside),
            Self.vector(inside), record.radius, record.halfHeight)
        guard result >= 0 else { throw PhysicsError.simulationFailed }
        return result == 1
    }
}
