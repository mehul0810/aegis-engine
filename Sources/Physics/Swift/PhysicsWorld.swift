import AegisPhysicsBridge
import Foundation
import simd

public struct PhysicsBody: Hashable, Sendable {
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

public enum PhysicsMotion: Sendable { case stationary, dynamic, kinematic, queryOnly }

public enum PhysicsError: Error, Equatable {
    case invalidInput, capacityReached, invalidBody, requiresDynamicBody, simulationFailed
}

/// A caller-owned local frame. Each public operation is serialized per world.
public final class PhysicsWorld: @unchecked Sendable {
    private struct Record { let native: UInt64; let motion: PhysicsMotion }
    private let lock = NSLock()
    private let identity = UUID()
    private let native: OpaquePointer
    private let maximumBodies: Int
    private var nextGeneration: UInt64 = 0
    private var records: [UInt64: Record] = [:]
    private var failed = false

    public init(maxBodies: Int, gravity: SIMD3<Float> = [0, -9.81, 0]) throws {
        guard (1...256).contains(maxBodies), Self.valid(gravity, limit: 1000) else {
            throw PhysicsError.invalidInput
        }
        guard let world = aegis_physics_create(UInt32(maxBodies), Self.vector(gravity)) else {
            throw PhysicsError.capacityReached
        }
        native = world
        maximumBodies = maxBodies
    }

    deinit { aegis_physics_destroy(native) }

    public func createBox(position: SIMD3<Float>, halfExtent: SIMD3<Float>,
                          motion: PhysicsMotion, mass: Float = 1) throws -> PhysicsBody {
        lock.lock()
        defer { lock.unlock() }
        guard !failed else { throw PhysicsError.simulationFailed }
        guard Self.valid(position, limit: 100_000), Self.valid(halfExtent, limit: 1_000),
              halfExtent.x >= 0.05, halfExtent.y >= 0.05, halfExtent.z >= 0.05,
              mass.isFinite, (0.001...100_000).contains(mass) else { throw PhysicsError.invalidInput }
        guard records.count < maximumBodies, nextGeneration < .max else { throw PhysicsError.capacityReached }
        let kind: Int32
        switch motion {
        case .stationary: kind = 0
        case .dynamic: kind = 1
        case .kinematic: kind = 2
        case .queryOnly: kind = 3
        }
        let id = aegis_physics_add_box(native, Self.vector(position), Self.vector(halfExtent), kind, mass)
        guard id != 0 else { throw PhysicsError.capacityReached }
        nextGeneration += 1
        records[nextGeneration] = Record(native: id, motion: motion)
        return PhysicsBody(world: identity, generation: nextGeneration)
    }

    private init(native: OpaquePointer, maximumBodies: Int) {
        self.native = native
        self.maximumBodies = maximumBodies
    }

    /// Creates an independent physics system including Jolt's contact and motion state.
    /// The mapping contains replacement handles belonging to the new world.
    public func clone() throws -> (world: PhysicsWorld, bodies: [PhysicsBody: PhysicsBody]) {
        lock.lock()
        defer { lock.unlock() }
        guard !failed else { throw PhysicsError.simulationFailed }
        let keys = records.keys.sorted()
        let old = keys.map { records[$0]!.native }
        var new = [UInt64](repeating: 0, count: keys.count)
        guard let copy = old.withUnsafeBufferPointer({ oldPtr in
            new.withUnsafeMutableBufferPointer { newPtr in
                aegis_physics_clone(native, oldPtr.baseAddress, newPtr.baseAddress, UInt32(keys.count))
            }
        }) else { throw PhysicsError.simulationFailed }
        let clone = PhysicsWorld(native: copy, maximumBodies: maximumBodies)
        var mapping: [PhysicsBody: PhysicsBody] = [:]
        for (index, key) in keys.enumerated() {
            clone.nextGeneration += 1
            clone.records[clone.nextGeneration] = Record(native: new[index], motion: records[key]!.motion)
            mapping[PhysicsBody(world: identity, generation: key)] =
                PhysicsBody(world: clone.identity, generation: clone.nextGeneration)
        }
        return (clone, mapping)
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

    /// Runs one physics tick. Jolt may have partially advanced on an update error;
    /// the world is invalidated and the caller should recreate it.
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
    private static func vector(_ value: SIMD3<Float>) -> AegisPhysicsVector {
        AegisPhysicsVector(x: value.x, y: value.y, z: value.z)
    }
    private static func valid(_ value: SIMD3<Float>, limit: Float) -> Bool {
        value.x.isFinite && value.y.isFinite && value.z.isFinite &&
        abs(value.x) <= limit && abs(value.y) <= limit && abs(value.z) <= limit
    }
}
