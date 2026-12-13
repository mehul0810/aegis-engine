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
    private struct CharacterRecord { let native: UInt64 }
    public static let maximumCharacters = 16
    /// Process-wide cap. Each world reserves a fixed scratch buffer of this size.
    public static let maximumActiveWorlds = Int(aegis_physics_max_active_worlds())
    public static let scratchAllocatorCapacityBytesPerWorld = Int(AEGIS_PHYSICS_TEMP_ALLOCATOR_CAPACITY_BYTES)
    private let lock = NSLock()
    private let identity = UUID()
    private let native: OpaquePointer
    private let maximumBodies: Int
    private let gravity: SIMD3<Float>
    private var nextGeneration: UInt64 = 0
    private var nextCharacterGeneration: UInt64 = 0
    private var records: [UInt64: Record] = [:]
    private var characterRecords: [UInt64: CharacterRecord] = [:]
    private var failed = false

    public init(maxBodies: Int, gravity: SIMD3<Float> = [0, -9.81, 0]) throws {
        guard (1...256).contains(maxBodies), Self.valid(gravity, limit: 1000) else {
            throw PhysicsError.invalidInput
        }
        var result = Int32(AEGIS_PHYSICS_WORLD_CREATE_FAILED)
        guard let world = aegis_physics_create(UInt32(maxBodies), Self.vector(gravity), &result) else {
            if result == AEGIS_PHYSICS_WORLD_CREATE_CAPACITY_REACHED {
                throw PhysicsError.capacityReached
            }
            throw PhysicsError.simulationFailed
        }
        native = world
        maximumBodies = maxBodies
        self.gravity = gravity
    }

    deinit { aegis_physics_destroy(native) }

    /// Creates a sphere with a radius between 0.05 and 1,000 metres.
    public func createSphere(position: SIMD3<Float>, radius: Float, motion: PhysicsMotion,
                             mass: Float = 1, surface: PhysicsSurface = PhysicsSurface()) throws -> PhysicsBody {
        lock.lock()
        defer { lock.unlock() }
        guard !failed else { throw PhysicsError.simulationFailed }
        guard Self.valid(position, limit: 100_000), radius.isFinite, (0.05...1_000).contains(radius),
              mass.isFinite, (0.001...100_000).contains(mass),
              surface.friction.isFinite, (0...1).contains(surface.friction),
              surface.restitution.isFinite, (0...1).contains(surface.restitution) else {
            throw PhysicsError.invalidInput
        }
        guard records.count < maximumBodies, nextGeneration < .max else { throw PhysicsError.capacityReached }
        let kind: Int32
        switch motion {
        case .stationary: kind = 0
        case .dynamic: kind = 1
        case .kinematic: kind = 2
        case .queryOnly: kind = 3
        }
        let id = aegis_physics_add_sphere(native, Self.vector(position), radius, kind, mass,
                                          surface.friction, surface.restitution)
        guard id != 0 else { throw PhysicsError.capacityReached }
        nextGeneration += 1
        records[nextGeneration] = Record(native: id, motion: motion)
        return PhysicsBody(world: identity, generation: nextGeneration)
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
        lock.lock()
        defer { lock.unlock() }
        guard !failed else { throw PhysicsError.simulationFailed }
        guard Self.valid(position, limit: 100_000), Self.valid(halfExtent, limit: 1_000),
              halfExtent.x >= 0.05, halfExtent.y >= 0.05, halfExtent.z >= 0.05,
              Self.valid(rotation), mass.isFinite, (0.001...100_000).contains(mass),
              surface.friction.isFinite, (0...1).contains(surface.friction),
              surface.restitution.isFinite, (0...1).contains(surface.restitution) else {
            throw PhysicsError.invalidInput
        }
        guard records.count < maximumBodies, nextGeneration < .max else { throw PhysicsError.capacityReached }
        let kind: Int32
        switch motion {
        case .stationary: kind = 0
        case .dynamic: kind = 1
        case .kinematic: kind = 2
        case .queryOnly: kind = 3
        }
        let orientation = AegisPhysicsQuaternion(x: rotation.x, y: rotation.y, z: rotation.z, w: rotation.w)
        let id = aegis_physics_add_box_with_surface(native, Self.vector(position), Self.vector(halfExtent),
                                       orientation, kind, mass, surface.friction, surface.restitution)
        guard id != 0 else { throw PhysicsError.capacityReached }
        nextGeneration += 1
        records[nextGeneration] = Record(native: id, motion: motion)
        return PhysicsBody(world: identity, generation: nextGeneration)
    }

    private init(native: OpaquePointer, maximumBodies: Int, gravity: SIMD3<Float>) {
        self.native = native
        self.maximumBodies = maximumBodies
        self.gravity = gravity
    }

    /// Creates an independent physics system including Jolt's contact and motion state.
    /// The mapping contains replacement handles belonging to the new world.
    public func clone() throws -> (world: PhysicsWorld, bodies: [PhysicsBody: PhysicsBody]) {
        lock.lock()
        defer { lock.unlock() }
        guard !failed else { throw PhysicsError.simulationFailed }
        guard characterRecords.isEmpty else { throw PhysicsError.charactersCannotBeCloned }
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
        let clone = PhysicsWorld(native: copy, maximumBodies: maximumBodies, gravity: gravity)
        var mapping: [PhysicsBody: PhysicsBody] = [:]
        for (index, key) in keys.enumerated() {
            clone.nextGeneration += 1
            clone.records[clone.nextGeneration] = Record(native: new[index], motion: records[key]!.motion)
            mapping[PhysicsBody(world: identity, generation: key)] =
                PhysicsBody(world: clone.identity, generation: clone.nextGeneration)
        }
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
        guard characterRecords.count < Self.maximumCharacters,
              nextCharacterGeneration < .max else { throw PhysicsError.capacityReached }
        let id = aegis_physics_add_capsule_character(native, Self.vector(feet), radius,
            cylinderHalfHeight, maxSlopeDegrees, stepHeight)
        guard id != 0 else { throw PhysicsError.capacityReached }
        nextCharacterGeneration += 1
        characterRecords[nextCharacterGeneration] = CharacterRecord(native: id)
        return PhysicsCharacter(world: identity, generation: nextCharacterGeneration)
    }

    /// Advances the character through one bounded fixed step. Horizontal velocity is relative to
    /// the supporting ground; its velocity is added while supported. Jump speed is a one-step
    /// request and has an effect only on walkable ground.
    public func moveCharacter(_ character: PhysicsCharacter, horizontalVelocity: SIMD3<Float>,
                              headingRadians: Float, jumpSpeed: Float = 0,
                              seconds: Float) throws {
        lock.lock()
        defer { lock.unlock() }
        guard Self.valid(horizontalVelocity, limit: 100), abs(horizontalVelocity.y) <= 1.0e-4,
              headingRadians.isFinite, abs(headingRadians) <= 100_000,
              jumpSpeed.isFinite, (0...20).contains(jumpSpeed),
              seconds.isFinite, seconds > 0, seconds <= 0.05 else { throw PhysicsError.invalidInput }
        let record = try find(character)
        guard aegis_physics_move_character(native, record.native, Self.vector(horizontalVelocity),
                                            headingRadians, jumpSpeed, seconds) != 0 else {
            throw PhysicsError.simulationFailed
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
        guard let match = records.first(where: { $0.value.native == result.body }) else {
            throw PhysicsError.simulationFailed
        }
        return PhysicsHit(body: PhysicsBody(world: identity, generation: match.key),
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
        guard let match = records.first(where: { $0.value.native == result.body }) else {
            throw PhysicsError.simulationFailed
        }
        return PhysicsOverlap(body: PhysicsBody(world: identity, generation: match.key),
                              depth: result.depth,
                              normal: [result.normal.x, result.normal.y, result.normal.z])
    }

    public func remove(_ body: PhysicsBody) throws {
        lock.lock()
        defer { lock.unlock() }
        let record = try find(body)
        guard aegis_physics_remove(native, record.native) != 0 else { throw PhysicsError.simulationFailed }
        records.removeValue(forKey: body.generation)
    }

    public func applyImpulse(_ impulse: SIMD3<Float>, to body: PhysicsBody) throws {
        lock.lock()
        defer { lock.unlock() }
        guard Self.valid(impulse, limit: 100_000) else { throw PhysicsError.invalidInput }
        let record = try find(body)
        guard record.motion == .dynamic else { throw PhysicsError.requiresDynamicBody }
        guard aegis_physics_impulse(native, record.native, Self.vector(impulse)) != 0 else {
            throw PhysicsError.simulationFailed
        }
    }

    public func transform(of body: PhysicsBody) throws -> PhysicsTransform {
        lock.lock()
        defer { lock.unlock() }
        var value = AegisPhysicsTransform()
        guard aegis_physics_transform(native, try find(body).native, &value) != 0 else {
            throw PhysicsError.simulationFailed
        }
        return PhysicsTransform(position: [value.position.x, value.position.y, value.position.z],
                                rotation: [value.rotation.x, value.rotation.y, value.rotation.z, value.rotation.w])
    }

    /// Runs one synchronous physics tick of at most 50 ms. Jolt may have partially
    /// advanced on an update error; the world is invalidated and must be recreated.
    public func step(seconds: Float) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !failed else { throw PhysicsError.simulationFailed }
        guard seconds.isFinite, seconds > 0, seconds <= 0.05 else { throw PhysicsError.invalidInput }
        guard aegis_physics_step(native, seconds) == 0 else {
            failed = true
            throw PhysicsError.simulationFailed
        }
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
