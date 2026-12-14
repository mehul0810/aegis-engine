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

extension Skeleton {
    /// Fit the two immediate ancestors of a wrist or ankle. All targets and
    /// the optional tip orientation are in skeleton space. Unreachable points
    /// clamp to the chain's reach. Only rigid, unscaled chains are supported.
    /// The caller owns contact lifetime and root movement.
    public func fitting(_ pose: Pose, tip: Int, to target: SIMD3<Float>,
                        bendDirection: SIMD3<Float>, tipOrientation: SIMD4<Float>? = nil) -> Pose? {
        guard joints.indices.contains(tip), let joint = joints[tip].parentIndex,
              let root = joints[joint].parentIndex, let matrices = globalMatrices(for: pose) else { return nil }
        var ancestor: Int? = tip
        while let index = ancestor {
            guard pose.locals[index].scale == SIMD3<Float>(repeating: 1) else { return nil }
            ancestor = joints[index].parentIndex
        }
        func position(_ index: Int) -> SIMD3<Float> {
            let p = matrices[index].columns.3
            return [p.x, p.y, p.z]
        }
        let a = position(root), b = position(joint), c = position(tip)
        guard let solve = TwoBoneReach.solve(root: a, joint: b, tip: c, target: target,
                                             bendDirection: bendDirection) else { return nil }
        let parent = joints[root].parentIndex.map { simd_quatf(matrices[$0]) } ?? simd_quatf(real: 1, imag: .zero)
        let upper = simd_quatf(from: simd_normalize(b - a), to: simd_normalize(solve.joint - a))
            * simd_quatf(matrices[root])
        let lower = simd_quatf(from: simd_normalize(c - b), to: simd_normalize(solve.tip - solve.joint))
            * simd_quatf(matrices[joint])
        var locals = pose.locals
        func setRotation(_ index: Int, _ rotation: simd_quatf) -> Bool {
            guard let value = Transform(translation: locals[index].translation, rotationXYZW: rotation.vector)
            else { return false }
            locals[index] = value
            return true
        }
        guard setRotation(root, parent.inverse * upper), setRotation(joint, upper.inverse * lower) else { return nil }
        if let tipOrientation {
            guard setRotation(tip, lower.inverse * simd_quatf(vector: tipOrientation)) else { return nil }
        }
        return self.pose(localTransforms: locals)
    }
}
