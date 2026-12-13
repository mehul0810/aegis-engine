import Foundation
import simd

/// Point-sized, fixed-step trajectory for game-owned hit logic. The consumer owns
/// damage, collision ordering, persistence and visual effects.
/// Call in the same serialized simulation tick as world updates.
public struct ProjectileTrace: Sendable {
    public enum Failure: Error, Equatable { case invalidInput, inactive }
    public enum Outcome: Sendable {
        case advanced(position: SIMD3<Float>)
        case impact(PhysicsRayHit)
        case expired(position: SIMD3<Float>)
    }
    public private(set) var position: SIMD3<Float>
    public private(set) var velocity: SIMD3<Float>
    public private(set) var remainingSeconds: Float
    public private(set) var isActive = true
    public let acceleration: SIMD3<Float>

    public init?(position: SIMD3<Float>, velocity: SIMD3<Float>, acceleration: SIMD3<Float>, lifetime: Float) {
        func bounded(_ v: SIMD3<Float>, _ maximum: Float) -> Bool {
            [v.x, v.y, v.z].allSatisfy { $0.isFinite && abs($0) <= maximum }
        }
        guard bounded(position, 100_000), bounded(velocity, 10_000), bounded(acceleration, 1_000),
              lifetime.isFinite, (0.001...60).contains(lifetime) else { return nil }
        self.position = position
        self.velocity = velocity
        self.acceleration = acceleration
        remainingSeconds = lifetime
    }

    /// Uses a straight chord for each step. A hit stops the trace at its first
    /// contact. Sensors and virtual characters follow the raycast contract.
    /// Contact time and velocity approximate the chord fraction under acceleration.
    /// A stationary step does not test for overlap.
    /// Invalid inputs or a failed query leave the trace unchanged.
    public mutating func advance(in world: PhysicsWorld, seconds: Float,
                                 filter: PhysicsRayFilter = [.stationary, .dynamic, .kinematic],
                                 excluding: PhysicsBody? = nil) throws -> Outcome {
        guard isActive else { throw Failure.inactive }
        guard seconds.isFinite, seconds > 0, seconds <= 0.05,
              filter.rawValue != 0, filter.rawValue & ~UInt32(15) == 0 else { throw Failure.invalidInput }
        let dt = min(seconds, remainingSeconds)
        let delta = velocity * dt + acceleration * (0.5 * dt * dt)
        let next = position + delta
        let nextVelocity = velocity + acceleration * dt
        guard [next.x, next.y, next.z].allSatisfy({ $0.isFinite && abs($0) <= 100_000 }),
              [nextVelocity.x, nextVelocity.y, nextVelocity.z].allSatisfy({ $0.isFinite && abs($0) <= 10_000 }),
              [delta.x, delta.y, delta.z].allSatisfy({ abs($0) <= 1_000 }) else { throw Failure.invalidInput }
        if simd_length_squared(delta) < 1e-12, let excluding {
            _ = try world.transform(of: excluding)
        }
        if simd_length_squared(delta) >= 1e-12, let hit = try world.raycast(from: position, displacement: delta, filter: filter, excluding: excluding) {
            position = hit.position
            velocity += acceleration * (dt * hit.fraction)
            remainingSeconds -= dt * hit.fraction
            isActive = false
            return .impact(hit)
        }
        position = next
        velocity = nextVelocity
        remainingSeconds = max(0, remainingSeconds - dt)
        if remainingSeconds == 0 {
            isActive = false
            return .expired(position: next)
        }
        return .advanced(position: next)
    }
}
