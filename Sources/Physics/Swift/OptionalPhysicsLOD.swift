import Foundation
import simd

/// Owns cosmetic dynamic boxes only. Mandatory game bodies are never registered here.
/// Call all methods and world operations from the same simulation executor. A stable
/// consumer identifier survives removal and recreation of the underlying body.
public final class OptionalPhysicsLOD<ID: Hashable> {
    public struct Grant: Sendable {
        public let maxActive: Int
        public let maxChanges: Int
        /// Optional cap on body creation this tick. Nil preserves legacy target-only behavior.
        public let maxAdmissions: Int?
        public init(maxActive: Int, maxChanges: Int, maxAdmissions: Int? = nil) {
            self.maxActive = maxActive
            self.maxChanges = maxChanges
            self.maxAdmissions = maxAdmissions
        }
    }
    public struct Result: Sendable {
        public let active: Int
        public let promoted: Int
        public let demoted: Int
        public let admissionFailed: Bool
    }
    public enum Failure: Error, Equatable { case invalidInput, capacityReached, duplicate, missing, inconsistentWorld }
    private struct Entry {
        let ordinal: UInt64
        let halfExtent: SIMD3<Float>
        let mass: Float
        let surface: PhysicsSurface
        let priority: Int
        var position: SIMD3<Float>
        var rotation: SIMD4<Float>
        var velocity: SIMD3<Float>
        var body: PhysicsBody?
    }
    private let world: PhysicsWorld
    private let capacity: Int
    private var ordinal: UInt64 = 0
    private var entries: [ID: Entry] = [:]

    public init(world: PhysicsWorld, maximumEntries: Int) throws {
        guard (1...256).contains(maximumEntries) else { throw Failure.invalidInput }
        self.world = world
        capacity = maximumEntries
    }

    deinit {
        for entry in entries.values {
            if let body = entry.body { try? world.remove(body) }
        }
    }

    /// Initially inactive. Higher priority wins, then proximity, then registration order.
    public func register(_ id: ID, position: SIMD3<Float>, halfExtent: SIMD3<Float>,
                         mass: Float = 1, surface: PhysicsSurface = .init(), priority: Int = 0) throws {
        guard entries[id] == nil else { throw Failure.duplicate }
        guard entries.count < capacity, ordinal < .max else { throw Failure.capacityReached }
        guard Self.validPosition(position), Self.validExtent(halfExtent),
              mass.isFinite, (0.001...100_000).contains(mass),
              surface.friction.isFinite, (0...1).contains(surface.friction),
              surface.restitution.isFinite, (0...1).contains(surface.restitution) else { throw Failure.invalidInput }
        ordinal += 1
        entries[id] = Entry(ordinal: ordinal, halfExtent: halfExtent, mass: mass, surface: surface,
                            priority: priority, position: position, rotation: [0, 0, 0, 1],
                            velocity: .zero, body: nil)
    }

    /// Remove one optional object and invalidate its active physics handle.
    public func unregister(_ id: ID) throws {
        guard let entry = entries[id] else { throw Failure.missing }
        if let body = entry.body { try world.remove(body) }
        entries.removeValue(forKey: id)
    }

    /// Returns the current body if admitted; callers must reacquire it after each tick.
    public func activeBody(for id: ID) throws -> PhysicsBody? {
        guard let entry = entries[id] else { throw Failure.missing }
        return entry.body
    }

    /// Demotion preserves position, orientation and linear velocity. Angular velocity,
    /// contacts and elapsed inactive simulation are not reconstructed.
    /// maxChanges counts body admissions and removals together. A grant below the
    /// current count may take multiple ticks to enforce.
    public func update(observer: SIMD3<Float>, grant: Grant) throws -> Result {
        guard Self.validPosition(observer), (0...capacity).contains(grant.maxActive),
              (0...capacity * 2).contains(grant.maxChanges),
              grant.maxAdmissions.map({ (0...capacity).contains($0) }) ?? true else {
            throw Failure.invalidInput
        }
        for id in entries.keys {
            guard var entry = entries[id], let body = entry.body else { continue }
            let state = try world.transform(of: body)
            let velocity = try world.velocity(at: state.position, of: body)
            entry.position = state.position
            entry.rotation = state.rotation
            entry.velocity = velocity
            entries[id] = entry
        }
        let ordered = entries.sorted { left, right in
            if left.value.priority != right.value.priority { return left.value.priority > right.value.priority }
            let l = simd_distance_squared(left.value.position, observer)
            let r = simd_distance_squared(right.value.position, observer)
            return l == r ? left.value.ordinal < right.value.ordinal : l < r
        }.map(\.key)
        let selected = Set(ordered.prefix(grant.maxActive))
        var changes = 0, demoted = 0, promoted = 0
        // Remove lowest-ranked bodies first. New admissions never evict mandatory work.
        for id in ordered.reversed() where changes < grant.maxChanges && !selected.contains(id) {
            guard var entry = entries[id], let body = entry.body else { continue }
            try world.remove(body)
            entry.body = nil
            entries[id] = entry
            changes += 1
            demoted += 1
        }
        var active = entries.values.reduce(0) { $0 + ($1.body == nil ? 0 : 1) }
        var admissionFailed = false
        for id in ordered where changes < grant.maxChanges && active < grant.maxActive &&
                promoted < (grant.maxAdmissions ?? capacity) && selected.contains(id) {
            guard var entry = entries[id], entry.body == nil else { continue }
            var staged: PhysicsBody?
            do {
                let body = try world.createBox(position: entry.position, halfExtent: entry.halfExtent,
                                               motion: .dynamic, mass: entry.mass,
                                               rotation: entry.rotation, surface: entry.surface)
                staged = body
                let impulse = entry.velocity * entry.mass
                if impulse != .zero { try world.applyImpulse(impulse, to: body) }
                entry.body = body
                entries[id] = entry
                active += 1
                promoted += 1
                changes += 1
            } catch PhysicsError.capacityReached {
                if let staged { try world.remove(staged) }
                admissionFailed = true
                break
            } catch {
                if let staged {
                    do { try world.remove(staged) } catch { throw Failure.inconsistentWorld }
                }
                throw error
            }
        }
        return Result(active: active, promoted: promoted, demoted: demoted, admissionFailed: admissionFailed)
    }

    private static func validPosition(_ value: SIMD3<Float>) -> Bool {
        [value.x, value.y, value.z].allSatisfy { $0.isFinite && abs($0) <= 100_000 }
    }
    private static func validExtent(_ value: SIMD3<Float>) -> Bool {
        [value.x, value.y, value.z].allSatisfy { $0.isFinite && (0.05...1000).contains($0) }
    }
}
