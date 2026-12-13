import Foundation
import simd

/// A bounded, stateless tire contact model. Distances are metres, velocities are
/// metres per second, forces are newtons, and time is measured in seconds.
///
/// The caller obtains contact geometry and compression from its suspension
/// query. Compression velocity is positive while the suspension compresses.
/// Tangential requests are forces in the supplied orthonormal contact basis.
/// This model does not integrate wheel angular velocity or apply forces.
public struct WheelSuspension: Sendable {
    public let restLength: Float
    public let springRate: Float
    public let damping: Float
    public let maximumLoad: Float
    public let friction: Float

    public init?(restLength: Float, springRate: Float, damping: Float,
                 maximumLoad: Float, friction: Float) {
        guard restLength.isFinite, (0.001...10).contains(restLength),
              springRate.isFinite, (0...10_000_000).contains(springRate),
              damping.isFinite, (0...1_000_000).contains(damping),
              maximumLoad.isFinite, (0...10_000_000).contains(maximumLoad),
              friction.isFinite, (0...4).contains(friction) else { return nil }
        self.restLength = restLength
        self.springRate = springRate
        self.damping = damping
        self.maximumLoad = maximumLoad
        self.friction = friction
    }

    public struct Contact: Sendable {
        public let length: Float
        public let compressionVelocity: Float
        public let normal: SIMD3<Float>
        public let forward: SIMD3<Float>
        public let longitudinalForce: Float
        public let lateralForce: Float

        /// Normal and forward are unit vectors in world space. Forward must be
        /// tangent to the surface. Lateral points along normal cross forward.
        public init(length: Float, compressionVelocity: Float, normal: SIMD3<Float>,
                    forward: SIMD3<Float>, longitudinalForce: Float, lateralForce: Float) {
            self.length = length
            self.compressionVelocity = compressionVelocity
            self.normal = normal
            self.forward = forward
            self.longitudinalForce = longitudinalForce
            self.lateralForce = lateralForce
        }
    }

    public struct Force: Equatable, Sendable {
        public let normalLoad: Float
        public let world: SIMD3<Float>
    }

    /// A missing contact produces zero force. Invalid or unreachable contact
    /// measurements return nil. Callers apply the result at the contact point.
    public func force(contact: Contact?) -> Force? {
        guard let contact else { return Force(normalLoad: 0, world: .zero) }
        let normal = contact.normal
        let forward = contact.forward
        guard contact.length.isFinite, (0...restLength).contains(contact.length),
              contact.compressionVelocity.isFinite, abs(contact.compressionVelocity) <= 1_000,
              contact.longitudinalForce.isFinite, abs(contact.longitudinalForce) <= 10_000_000,
              contact.lateralForce.isFinite, abs(contact.lateralForce) <= 10_000_000,
              [normal.x, normal.y, normal.z, forward.x, forward.y, forward.z].allSatisfy(\.isFinite),
              abs(simd_length_squared(normal) - 1) <= 0.001,
              abs(simd_length_squared(forward) - 1) <= 0.001,
              abs(simd_dot(normal, forward)) <= 0.001 else { return nil }

        let load = min(maximumLoad, max(0, springRate * (restLength - contact.length)
                                       + damping * contact.compressionVelocity))
        let requested = SIMD2(contact.longitudinalForce, contact.lateralForce)
        let magnitude = simd_length(requested)
        let available = friction * load
        let scale: Float = magnitude > available ? available / magnitude : 1
        let lateral = simd_cross(normal, forward)
        let result = normal * load + (forward * requested.x + lateral * requested.y) * scale
        guard result.x.isFinite, result.y.isFinite, result.z.isFinite else { return nil }
        return Force(normalLoad: load, world: result)
    }
}

extension WheelSuspension {
    public struct Sample: Sendable {
        public let ground: PhysicsBody
        public let point: SIMD3<Float>
        public let length: Float
        public let force: Force
    }

    /// Query a point tire against static or kinematic ground. Supply a world-space mount,
    /// unit travel and heading vectors, radius in metres, drive/brake demand in newtons,
    /// and lateral resistance in N/(m/s). Sample all wheels before applying any impulses.
    /// The caller owns the entire fixed tick and must prevent concurrent mutations.
    public func sample(in world: PhysicsWorld, chassis: PhysicsBody, mount: SIMD3<Float>,
                       down: SIMD3<Float>, forward: SIMD3<Float>, radius: Float,
                       longitudinalForce: Float, lateralResistance: Float) throws -> Sample? {
        guard (0.01...5).contains(radius), (0...1_000_000).contains(lateralResistance),
              abs(longitudinalForce) <= 10_000_000,
              abs(simd_length_squared(down) - 1) <= 0.001,
              abs(simd_length_squared(forward) - 1) <= 0.001,
              abs(simd_dot(down, forward)) <= 0.001 else { throw PhysicsError.invalidInput }
        try world.requireDynamic(chassis)
        guard let hit = try world.raycast(from: mount, displacement: down * (restLength + radius),
                                          filter: [.stationary, .kinematic]) else { return nil }
        // Reject inside hits, walls and undersides. The normal must oppose suspension travel.
        let alignment = -simd_dot(down, hit.normal)
        guard hit.distance > 0, alignment >= 0.5 else { return nil }
        let tangent = simd_normalize(forward - hit.normal * simd_dot(forward, hit.normal))
        let surfaceVelocity = try world.velocity(at: hit.position, of: hit.body)
        let relative = try world.velocity(at: hit.position, of: chassis) - surfaceVelocity
        let slip = simd_dot(relative, simd_cross(hit.normal, tangent))
        let length = min(restLength, max(0, hit.distance - radius))
        // Point velocity includes rotation of the chassis-mounted ray on slopes.
        let compression = -simd_dot(relative, hit.normal) / alignment
        let contact = Contact(length: length, compressionVelocity: compression,
                              normal: hit.normal, forward: tangent, longitudinalForce: longitudinalForce,
                              lateralForce: min(10_000_000, max(-10_000_000, -slip * lateralResistance)))
        guard let force = force(contact: contact) else { throw PhysicsError.invalidInput }
        return Sample(ground: hit.body, point: hit.position, length: length, force: force)
    }
}
