import simd

/// Positions for one joint chain after moving its tip toward a target.
public struct TwoBoneReach: Equatable, Sendable {
    public let joint: SIMD3<Float>
    public let tip: SIMD3<Float>

    /// Preserve the two segment lengths. The root stays fixed and unreachable targets
    /// are clamped to the chain's reach. Use local coordinates when working in a large world.
    /// The supplied direction selects the bend plane. If it is parallel to the target
    /// axis, the solver uses the existing joint to select the plane.
    public static func solve(root: SIMD3<Float>, joint: SIMD3<Float>, tip: SIMD3<Float>,
                             target: SIMD3<Float>, bendDirection: SIMD3<Float>) -> Self? {
        let upper = simd_length(joint - root)
        let lower = simd_length(tip - joint)
        let reach = upper + lower
        guard upper > 0, lower > 0, reach.isFinite,
              bendDirection.indices.allSatisfy({ bendDirection[$0].isFinite }) else { return nil }
        let toTarget = target - root
        let distance = simd_length(toTarget)
        let toTip = tip - root
        let tipDistance = simd_length(toTip)
        guard distance.isFinite, tipDistance.isFinite else { return nil }

        let tolerance = reach * 0.000_01
        let minimum = max(tolerance, abs(upper - lower))
        guard reach > tolerance, min(upper, lower) > tolerance else { return nil }
        // A completely folded equal-length chain has no preferred reach axis.
        guard distance > tolerance || tipDistance > tolerance else { return nil }
        let axis = distance > tolerance ? toTarget / distance : toTip / tipDistance
        let radius = min(reach, max(minimum, distance))

        // Use a unit-scale triangle so the cosine construction does not square large lengths.
        let a = upper / reach
        let b = lower / reach
        let r = radius / reach
        let along = (a * a - b * b + r * r) / (2 * r)
        let height = sqrt(max(0, a * a - along * along))
        let projected = bendDirection - axis * simd_dot(bendDirection, axis)
        let length = simd_length(projected)
        let bend: SIMD3<Float>
        if length.isFinite, length > 0.000_01 {
            bend = projected / length
        } else {
            let original = joint - root
            let fallback = original - axis * simd_dot(original, axis)
            let fallbackLength = simd_length(fallback)
            guard fallbackLength.isFinite, fallbackLength > tolerance else { return nil }
            bend = fallback / fallbackLength
        }
        let bentJoint = root + (axis * along + bend * height) * reach
        let reachedTip = root + axis * radius
        guard bentJoint.indices.allSatisfy({ bentJoint[$0].isFinite && reachedTip[$0].isFinite }) else {
            return nil
        }
        return Self(joint: bentJoint, tip: reachedTip)
    }
}
