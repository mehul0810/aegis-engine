import Foundation

/// Manages bounded stationary collision bodies for caller-owned sector identifiers.
/// The caller schedules requests, activation, stepping and queries on one simulation
/// executor. Manager calls and world replacement are serialized. The caller must still
/// order a complete simulation tick. Do not remove managed bodies directly.
/// Coordinates remain relative to the PhysicsWorld's caller-chosen local frame.
public final class PhysicsCollisionSectors<ID: Hashable & Sendable>: @unchecked Sendable {
    public struct Ticket: Sendable {
        fileprivate let owner: UUID
        fileprivate let id: ID
        fileprivate let generation: UInt64
    }
    public struct Mesh: Sendable {
        public let position: SIMD3<Float>
        public let vertices: [SIMD3<Float>]
        public let indices: [UInt32]
        public let rotation: SIMD4<Float>
        public let surface: PhysicsSurface

        public init(position: SIMD3<Float>, vertices: [SIMD3<Float>], indices: [UInt32],
                    rotation: SIMD4<Float> = [0, 0, 0, 1], surface: PhysicsSurface = .init()) {
            self.position = position
            self.vertices = vertices
            self.indices = indices
            self.rotation = rotation
            self.surface = surface
        }
    }
    public enum Error: Swift.Error, Equatable {
        case invalidBudget, capacityReached, staleTicket, invalidMesh, inconsistentWorld
    }
    private struct Entry {
        let body: PhysicsBody
        let bytes: Int
    }
    private let world: PhysicsWorld
    private let maximumSectors: Int
    private let maximumBytes: Int
    private let identity = UUID()
    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var pending: [ID: UInt64] = [:]
    private var active: [ID: Entry] = [:]
    private var bytes = 0
    private var broken = false

    /// The byte limit includes old and staged source geometry during replacement.
    /// It estimates vertex and index payloads, not Jolt's cooked or allocator memory.
    public init(world: PhysicsWorld, maximumSectors: Int, maximumEstimatedBytes: Int) throws {
        guard (1...256).contains(maximumSectors), maximumEstimatedBytes > 0 else { throw Error.invalidBudget }
        self.world = world
        self.maximumSectors = maximumSectors
        self.maximumBytes = maximumEstimatedBytes
    }

    deinit {
        for entry in active.values { try? world.remove(entry.body) }
    }

    /// Starting another request for the same identifier invalidates the prior ticket.
    public func request(_ id: ID) throws -> Ticket {
        lock.lock()
        defer { lock.unlock() }
        guard !broken else { throw Error.inconsistentWorld }
        guard generation < .max else { throw Error.capacityReached }
        let reserved = active.count + pending.keys.reduce(into: 0) { count, key in
            if active[key] == nil { count += 1 }
        }
        guard pending[id] != nil || active[id] != nil || reserved < maximumSectors else {
            throw Error.capacityReached
        }
        generation += 1
        pending[id] = generation
        return Ticket(owner: identity, id: id, generation: generation)
    }

    /// Stages a new body first. On cooking or admission failure, the old body remains.
    /// Direct world queries cannot observe a partially replaced body.
    @discardableResult
    public func activate(_ mesh: Mesh, using ticket: Ticket) throws -> PhysicsBody {
        lock.lock()
        defer { lock.unlock() }
        guard !broken else { throw Error.inconsistentWorld }
        guard ticket.owner == identity, pending[ticket.id] == ticket.generation else { throw Error.staleTicket }
        guard (3...2048).contains(mesh.vertices.count), (3...12288).contains(mesh.indices.count),
              mesh.indices.count.isMultiple(of: 3) else { throw Error.invalidMesh }
        let incoming = mesh.vertices.count * MemoryLayout<SIMD3<Float>>.stride +
                       mesh.indices.count * MemoryLayout<UInt32>.stride
        guard incoming <= maximumBytes, bytes <= maximumBytes - incoming else { throw Error.capacityReached }
        let staged: PhysicsBody
        do {
            staged = try world.replaceStaticMesh(active[ticket.id]?.body, position: mesh.position,
                                                 vertices: mesh.vertices, indices: mesh.indices,
                                                 rotation: mesh.rotation, surface: mesh.surface)
        } catch PhysicsError.invalidBody {
            broken = true
            throw Error.inconsistentWorld
        }
        if let old = active[ticket.id] { bytes -= old.bytes }
        active[ticket.id] = Entry(body: staged, bytes: incoming)
        bytes += incoming
        pending.removeValue(forKey: ticket.id)
        return staged
    }

    /// Cancels only this pending request. Existing collision remains active.
    /// A superseded or already consumed ticket cannot cancel a newer request.
    public func cancel(_ ticket: Ticket) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !broken else { throw Error.inconsistentWorld }
        guard ticket.owner == identity, pending[ticket.id] == ticket.generation else { throw Error.staleTicket }
        pending.removeValue(forKey: ticket.id)
    }

    /// Cancels pending work and removes the active collision body, if present.
    public func unload(_ id: ID) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !broken else { throw Error.inconsistentWorld }
        if let entry = active[id] {
            do { try world.remove(entry.body) }
            catch { broken = true; throw Error.inconsistentWorld }
            bytes -= entry.bytes
            active.removeValue(forKey: id)
        }
        pending.removeValue(forKey: id)
    }
}
