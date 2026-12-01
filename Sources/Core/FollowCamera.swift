import simd

/// Optional camera-only boxes, expressed relative to a shared world-space origin.
/// These do not affect walking or vehicle collision.
public struct CameraOccluders: Sendable {
    public struct Volume: Sendable {
        public let lower: SIMD3<Float>
        public let upper: SIMD3<Float>

        public init?(lower: SIMD3<Float>, upper: SIMD3<Float>) {
            for axis in 0..<3 {
                guard (-1024...1024).contains(lower[axis]), (-1024...1024).contains(upper[axis]),
                      lower[axis] < upper[axis] else { return nil }
            }
            self.lower = lower
            self.upper = upper
        }
    }

    public static let limit = 64
    public static let empty = CameraOccluders(validated: [], origin: .zero)
    let volumes: [Volume]
    public let origin: SIMD3<Float>

    private init(validated: [Volume], origin: SIMD3<Float>) {
        volumes = validated
        self.origin = origin
    }

    public init?(_ volumes: [Volume]) {
        self.init(volumes, origin: .zero)
    }

    /// Places the bounded local volumes at a finite world-space origin.
    public init?(_ volumes: [Volume], origin: SIMD3<Float>) {
        guard volumes.count <= Self.limit else { return nil }
        guard origin.x.isFinite, origin.y.isFinite, origin.z.isFinite else { return nil }
        self.volumes = volumes
        self.origin = origin
    }
}

/// Clips the horizontal follow-camera arm before it crosses scene geometry.
/// This is a conservative footprint test, not a height-aware camera system.
public enum FollowCamera {
    public static func clearDistance(from anchor: SIMD2<Float>, toward eye: SIMD2<Float>,
                                     blockers: [Bounds], padding: Float = 0.15) -> Float {
        clip(from: anchor, toward: eye, blockers: blockers, padding: padding).distance
    }

    // Order is stable within the supplied blocker array. Ties keep the first limiting wall.
    static func clip(from anchor: SIMD2<Float>, toward eye: SIMD2<Float>,
                     blockers: [Bounds], padding: Float) -> (distance: Float, wall: Int?) {
        let delta = eye - anchor
        let length = simd_length(delta)
        guard length.isFinite, length > 0, padding.isFinite, padding >= 0 else { return (0, nil) }
        var fraction: Float = 1
        var wall: Int?
        let clearance = SIMD2<Float>(repeating: padding)
        for (index, box) in blockers.enumerated() {
            var enter: Float = 0
            var leave = fraction
            var intersects = true
            for axis in 0..<2 {
                let lower = box.lower[axis] - clearance[axis]
                let upper = box.upper[axis] + clearance[axis]
                if delta[axis] == 0 {
                    if anchor[axis] < lower || anchor[axis] > upper {
                        intersects = false
                        break
                    }
                } else {
                    let a = (lower - anchor[axis]) / delta[axis]
                    let b = (upper - anchor[axis]) / delta[axis]
                    enter = max(enter, min(a, b))
                    leave = min(leave, max(a, b))
                    if enter > leave {
                        intersects = false
                        break
                    }
                }
            }
            if intersects {
                if enter < fraction { wall = index }
                fraction = enter
            }
        }
        return (fraction * length, wall)
    }

    /// Shortens the 3D target-to-eye segment only when the existing wall clearance remains valid.
    /// Both the anchor-to-candidate and original-eye-to-candidate paths must clear known walls.
    /// If a safe camera cannot be established, preserves the existing eye.
    public static func clearEye(anchor: SIMD2<Float>, target: SIMD3<Float>, eye: SIMD3<Float>,
                                blockers: [Bounds], occluders: CameraOccluders) -> SIMD3<Float> {
        guard !occluders.volumes.isEmpty,
              anchor.x.isFinite, anchor.y.isFinite,
              (0..<3).allSatisfy({ target[$0].isFinite && eye[$0].isFinite }) else { return eye }
        let delta = eye - target
        let localTarget = target - occluders.origin
        let originalArm = SIMD2<Float>(eye.x, eye.z) - anchor
        let armSquared = simd_length_squared(originalArm)
        guard armSquared.isFinite, armSquared > 0, simd_length_squared(delta).isFinite,
              localTarget.x.isFinite, localTarget.y.isFinite, localTarget.z.isFinite else { return eye }
        var fraction: Float = 1
        var hit = false
        let padding: Float = 0.15
        for volume in occluders.volumes {
            var enter: Float = 0
            var leave = fraction
            var intersects = true
            for axis in 0..<3 {
                let lower = volume.lower[axis] - padding
                let upper = volume.upper[axis] + padding
                if delta[axis] == 0 {
                    if localTarget[axis] < lower || localTarget[axis] > upper {
                        intersects = false
                        break
                    }
                } else {
                    let a = (lower - localTarget[axis]) / delta[axis]
                    let b = (upper - localTarget[axis]) / delta[axis]
                    enter = max(enter, min(a, b))
                    leave = min(leave, max(a, b))
                    if enter > leave {
                        intersects = false
                        break
                    }
                }
            }
            if intersects {
                fraction = enter
                hit = true
            }
        }
        guard hit else { return eye }
        let candidate = target + delta * fraction
        let originalPlan = SIMD2<Float>(eye.x, eye.z)
        let candidatePlan = SIMD2<Float>(candidate.x, candidate.z)
        let candidateArm = SIMD2<Float>(candidate.x, candidate.z) - anchor
        let candidateDistance = simd_length(candidateArm)
        let movementDistance = simd_distance(originalPlan, candidatePlan)
        let targetDistance = simd_distance(candidate, target)
        guard candidateDistance.isFinite, movementDistance.isFinite, targetDistance.isFinite, targetDistance >= 0.25,
              simd_dot(candidateArm, originalArm) >= 0,
              clearDistance(from: anchor, toward: candidatePlan, blockers: blockers) >= candidateDistance,
              clearDistance(from: originalPlan, toward: candidatePlan, blockers: blockers) >= movementDistance
        else { return eye }
        return candidate
    }
}
