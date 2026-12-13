import Foundation
import simd

/// Caller-authored, bounded rigid-body fracture. Owns every body it creates.
/// Order calls with world stepping and queries on the same simulation executor.
public final class BreakableAssembly {
    public struct Fragment: Sendable {
        public let offset: SIMD3<Float>
        public let halfExtent: SIMD3<Float>
        public let mass: Float
        public init(offset: SIMD3<Float>, halfExtent: SIMD3<Float>, mass: Float) {
            self.offset = offset
            self.halfExtent = halfExtent
            self.mass = mass
        }
    }
    public enum Status: Equatable { case intact, broken, unloaded }
    public enum Failure: Error, Equatable { case invalidInput, invalidState, inconsistentWorld }
    private let world: PhysicsWorld
    private let origin: SIMD3<Float>
    private let fragments: [Fragment]
    private let threshold: Float
    private let lifetime: Float
    private var source: PhysicsBody?
    private var shards: [PhysicsBody] = []
    private var remaining: Float = 0
    public private(set) var status: Status = .intact

    /// Fragment count is capped at eight. The caller provisions simultaneous
    /// source and fragment body capacity. Impulse is in newton-seconds.
    public init(world: PhysicsWorld, position: SIMD3<Float>, halfExtent: SIMD3<Float>,
                fragments: [Fragment], fractureImpulse: Float, fragmentLifetime: Float) throws {
        guard (1...8).contains(fragments.count), fractureImpulse.isFinite,
              (0.001...100_000).contains(fractureImpulse), fragmentLifetime.isFinite,
              (0.01...60).contains(fragmentLifetime),
              fragments.allSatisfy({ fragment in
                  [fragment.offset.x, fragment.offset.y, fragment.offset.z,
                   fragment.halfExtent.x, fragment.halfExtent.y, fragment.halfExtent.z,
                   fragment.mass].allSatisfy(\.isFinite) &&
                  abs(fragment.offset.x) <= 1000 && abs(fragment.offset.y) <= 1000 && abs(fragment.offset.z) <= 1000 &&
                  (0.05...1000).contains(fragment.halfExtent.x) &&
                  (0.05...1000).contains(fragment.halfExtent.y) &&
                  (0.05...1000).contains(fragment.halfExtent.z) &&
                  (0.001...100_000).contains(fragment.mass)
              }) else { throw Failure.invalidInput }
        self.world = world
        origin = position
        self.fragments = fragments
        threshold = fractureImpulse
        lifetime = fragmentLifetime
        source = try world.createBox(position: position, halfExtent: halfExtent, motion: .stationary)
    }

    deinit {
        if let source { try? world.remove(source) }
        for body in shards { try? world.remove(body) }
    }

    /// Estimate impulse from a newly touching solid pair and caller-provided
    /// effective mass. The estimate excludes restitution and solver corrections.
    @discardableResult
    public func impact(contact: PhysicsContact, effectiveMass: Float, fragmentGrant: Int = 8) throws -> Bool {
        guard effectiveMass.isFinite, (0.001...100_000).contains(effectiveMass) else { throw Failure.invalidInput }
        guard let source, contact.phase == .began, !contact.isSensor, contact.penetration >= 0,
              contact.first == source || contact.second == source else { return false }
        let magnitude = min(contact.closingSpeed * effectiveMass, 100_000)
        return try impact(impulse: contact.normal * (contact.first == source ? -magnitude : magnitude),
                          fragmentGrant: fragmentGrant)
    }

    /// An individual impact at or above the authored threshold fractures once.
    /// Insufficient impacts leave damage tracking to the consumer.
    @discardableResult
    public func impact(impulse: SIMD3<Float>, fragmentGrant: Int = 8) throws -> Bool {
        guard fragmentGrant >= 0 else { throw Failure.invalidInput }
        guard status != .unloaded else { throw Failure.invalidState }
        guard impulse.x.isFinite, impulse.y.isFinite, impulse.z.isFinite,
              abs(impulse.x) <= 100_000, abs(impulse.y) <= 100_000, abs(impulse.z) <= 100_000 else {
            throw Failure.invalidInput
        }
        guard status == .intact, simd_length(impulse) >= threshold, let source else { return false }
        // Preserve the collision change when optional debris cannot be funded.
        if fragmentGrant < fragments.count {
            try world.remove(source)
            self.source = nil
            status = .broken
            remaining = lifetime
            return true
        }
        var staged: [PhysicsBody] = []
        do {
            for fragment in fragments {
                let body = try world.createBox(position: origin + fragment.offset,
                                               halfExtent: fragment.halfExtent,
                                               motion: .dynamic, mass: fragment.mass)
                staged.append(body)
                try world.applyImpulse(impulse / Float(fragments.count), to: body)
            }
            try world.remove(source)
        } catch {
            for body in staged { try? world.remove(body) }
            throw error
        }
        self.source = nil
        shards = staged
        remaining = lifetime
        status = .broken
        return true
    }

    /// Advance only on the owning simulation tick. Expiry destroys fragments.
    public func advance(seconds: Float) throws {
        guard seconds.isFinite, seconds > 0, seconds <= 0.05 else { throw Failure.invalidInput }
        if status == .broken {
            remaining -= seconds
            if remaining <= 0 { try unload() }
        }
    }

    public func unload() throws {
        guard status != .unloaded else { return }
        if let source { try world.remove(source); self.source = nil }
        while let body = shards.last {
            try world.remove(body)
            shards.removeLast()
        }
        status = .unloaded
    }
}
