import simd

/// World-space position and normalized rotation for one animation or ragdoll bone.
public struct RagdollBonePose: Sendable, Equatable {
    public let position: SIMD3<Float>
    public let rotation: SIMD4<Float>

    public init?(position: SIMD3<Float>, rotation: SIMD4<Float>) {
        guard [position.x, position.y, position.z, rotation.x, rotation.y, rotation.z, rotation.w]
                .allSatisfy(\.isFinite),
              max(abs(position.x), max(abs(position.y), abs(position.z))) <= 100_000,
              (0.998...1.002).contains(simd_length_squared(rotation)) else { return nil }
        self.position = position
        self.rotation = simd_normalize(rotation)
    }

    public init?(_ transform: PhysicsTransform) {
        self.init(position: transform.position, rotation: transform.rotation)
    }
}

/// Blends corresponding world-space animation and simulation bone poses.
/// Hierarchy and conversion back to local space belong to the animation consumer.
public enum RagdollPose {
    public static func blend(animation: [RagdollBonePose], physics: [RagdollBonePose],
                             weight: Float) -> [RagdollBonePose]? {
        guard !animation.isEmpty, animation.count <= 64, animation.count == physics.count,
              weight.isFinite, (0...1).contains(weight) else { return nil }
        return zip(animation, physics).map { a, p in
            let q = simd_slerp(simd_quatf(vector: a.rotation), simd_quatf(vector: p.rotation), weight)
            return RagdollBonePose(position: simd_mix(a.position, p.position, SIMD3(repeating: weight)),
                                   rotation: q.vector)!
        }
    }
}
