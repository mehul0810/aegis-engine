import AegisCore
import Foundation
import simd

extension CharacterLabAsset {
    static let restingVergence: Float = 0.018

    static func gaitAmount(_ tick: Int) -> Float {
        let t = Float(tick)
        func ramp(_ v: Float) -> Float {
            let u = min(1, max(0, v))
            return u * u * (3 - 2 * u)
        }
        return ramp(t / 9) * ramp((57 - t) / 10)
    }

    // Short events need their exact sample even on a reduced pose cadence.
    static func eyelidClosure(_ tick: Int) -> Float {
        func ease(_ x: Float) -> Float {
            let t = min(1, max(0, x))
            return t * t * (3 - 2 * t)
        }
        let t = Float(tick % 96)
        return ease((t - 17) / 2) * ease((23 - t) / 4)
            + ease((t - 71) / 2) * ease((76 - t) / 3)
    }

    /// Four seconds. Two strides settle into a breathing hold and a smile.
    /// Foot targets move backwards on the stance half of this treadmill cycle.
    func pose(tick: Int, articulateArms: Bool = false, stanceShiftCM: Float? = nil,
              swingAllowance: Float = 0) throws -> Skeleton.Pose {
        let t = Float(tick % 96)
        func ease(_ value: Float) -> Float {
            let v = min(1, max(0, value))
            return v * v * (3 - 2 * v)
        }
        let phase = t * (.pi / 12)
        let gait = Self.gaitAmount(tick % 96)
        let turn = sin(t * (.pi / 48))
        // Sample each event from the absolute tick so a scrub and a replay
        // have the same eyelid seal and the same lead into each glance.
        func pulse(_ start: Float, _ peak: Float, _ end: Float) -> Float {
            ease((t - start) / (peak - start)) * ease((end - t) / (end - peak))
        }
        let blink = Self.eyelidClosure(tick)
        let smile = ease((t - 50) / 13) * ease((94 - t) / 14)
        let glance = 0.115 * pulse(4, 6, 16) - 0.092 * pulse(39, 41, 50)
        let lookDown = pulse(16, 20, 31)
        let browBeat = pulse(44, 50, 62)
        let settle = pulse(47, 55, 66)
        let scale = height / 175
        let x = V(1, 0, 0)
        let y = V(0, 1, 0)
        var locals = rig.restPose.locals
        func set(_ i: Int, _ axis: V, _ angle: Float, delta: V = .zero, pitch: Float = 0) throws {
            var rotation = simd_quatf(angle: angle, axis: axis)
            if pitch != 0 { rotation = rotation * simd_quatf(angle: pitch, axis: x) }
            guard
                let transform = Skeleton.Transform(
                    translation: locals[i].translation + delta,
                    rotationXYZW: rotation.vector)
            else { throw Failure.invalidPose }
            locals[i] = transform
        }
        let step = gait * sin(phase)
        let sweep = gait * cos(phase)
        let drop: Float = 1.3 + 2.5 * step * step
        // Positive sweep lifts the +X shoe. Transfer weight to the
        // opposite leg, then absorb the stop without moving the foot IK.
        let lateral = -1.65 * sweep + 0.65 * turn + (stanceShiftCM ?? 0) / scale
        try set(0, y, -0.073 * step,
                delta: scale * V(lateral, -drop - 0.55 * settle, 0.45 * settle))
        try set(1, y, 0.098 * step + 0.038 * turn, pitch: 0.018 * settle)
        try set(2, x, 0.016 * turn + 0.022 * gait, delta: [0, 0.22 * turn, 0])
        try set(3, y, 0.24 * turn - 0.045 * step)
        try set(4, x, 0.033 * sin(phase / 2) + 0.046 * smile)
        for base in [5, 15] {
            let side: Float = base == 5 ? 1 : -1
            let gaze = -0.13 * turn - Self.restingVergence * side + glance
            try set(base + 6, y, gaze, pitch: 0.067 * lookDown)
            // Both controls reach the original fitted endpoint at closure.
            let upper = blink + (1 - blink) * 0.11 * lookDown
            let lower = blink + (1 - blink) * 0.14 * smile
            try set(base + 7, x, 0, delta: [0, -upper, 0.16 * upper])
            try set(base == 5 ? 25 : 26, x, 0, delta: [0, lower, 0.18 * lower])
            let corner = smile * (1 + side * 0.06)
            try set(base + 8, x, 0, delta: [0.39 * side * corner, 0.31 * corner, 0.08 * corner])
            let brow = 0.09 * smile + (0.15 + 0.04 * side) * browBeat
            try set(base + 9, x, 0, delta: [0, brow, 0.04 * smile])
            // The hand trails the forearm through swing and relaxes on stopping.
            try set(base + 5, x, side * 0.083 * gait * sin(phase - 0.58) - 0.045 * settle)
        }
        guard var pose = rig.pose(localTransforms: locals) else { throw Failure.invalidPose }
        for base in [5, 15] {
            let side: Float = base == 5 ? 1 : -1
            let ankle = joints[base + 2]
            let lift = max(0, side * sweep)
            let foot = stanceShiftCM != nil ? V(side * scale * 10, ankle.y, 0) : V(
                side * scale * (11 - 2 * gait), ankle.y + scale * 7 * lift * lift,
                ankle.z + scale * 18 * step * side)
            guard let location = rig.globalMatrices(for: pose)?[base + 3].columns.3 else {
                throw Failure.invalidPose
            }
            let shoulder = V(location.x, location.y, location.z)
            let reach =
                simd_length(joints[base + 4] - joints[base + 3]) + simd_length(joints[base + 5] - joints[base + 4])
            let armSwing = side * gait * sin(phase - 0.23)
            // On the backward pass the fingers curl toward the thigh.
            // Compensate for a narrower shoulder span before solving
            // the arm. Preserve authored wrist targets and resting reach.
            let span = abs(joints[base + 3].x - joints[0].x)
            let clearance = detailed ? min(4, max(0, 19.53 * scale - span) * 1.38) : 0
            let outward = clearance * ease((armSwing - 0.10) / 0.72)
            let swing = V(side * (10 + swingAllowance + outward), -49, 7 - 16 * armSwing + 1.5 * settle)
            // Flex the leading elbow during forward swing, then extend it
            // smoothly on the return. Keep the unextended rig's take intact.
            let lead = articulateArms ? ease(-armSwing) : 0
            let wrist = shoulder + simd_normalize(swing) * (reach * (0.952 - 0.105 * lead))
            guard
                let leg = rig.fitting(
                    pose, tip: base + 2, to: foot, bendDirection: [0.09 * side, 0, 1],
                    tipOrientation: [0, 0, 0, 1]),
                let arm = rig.fitting(leg, tip: base + 5, to: wrist, bendDirection: [0.33 * side, 0, -1])
            else { throw Failure.invalidPose }
            pose = arm
        }
        return pose
    }

    /// Compare the solved motion at all 96 instants, including the soles
    /// of the actual bound shoes, not just the centre of the ankle.
    func checkMotion() throws -> Float {
        let footwear = bindings.map(\.1).filter { $0.mesh.materials[0].handle.rawValue == 3 }
        var worst: Float = 0
        let zero = try pose(tick: 0)
        guard try pose(tick: 96).locals == zero.locals else { throw Failure.invalidPose }
        var largest = [Float](repeating: 0, count: joints.count)
        guard let start = rig.globalMatrices(for: zero) else { throw Failure.invalidPose }
        for tick in 0..<96 {
            let current = try pose(tick: tick)
            guard let globals = rig.globalMatrices(for: current), let palette = rig.skinningMatrices(for: current)
            else { throw Failure.invalidPose }
            for i in joints.indices {
                largest[i] = max(largest[i], simd_distance(globals[i].columns.3, start[i].columns.3))
            }
            var low = Float.infinity
            for part in footwear {
                for (v, row) in zip(part.mesh.vertices, part.influences) {
                    var y: Float = 0
                    for i in 0..<4 where row.weights[i] > 0 {
                        let matrix = palette[Int(row.jointIndices[i])]
                        y += (matrix * SIMD4(v.position, 1)).y * row.weights[i]
                    }
                    low = min(low, y)
                }
            }
            worst = max(worst, abs(low))
        }
        guard worst < 0.1, [7, 17, 10, 20].allSatisfy({ largest[$0] > 5 }),
            try pose(tick: 19).locals[12] != zero.locals[12],
            try pose(tick: 68).locals[23] != zero.locals[23]
        else { throw Failure.invalidPose }
        // At peak lift the pelvis must be on the stance side. Comparing
        // relative to rest also works when a fitted pack is off centre.
        for tick in [12, 24] {
            let shift = try pose(tick: tick).locals[0].translation.x - zero.locals[0].translation.x
            let support: Float = tick == 12 ? 1 : -1
            guard support * shift > 0 else { throw Failure.invalidPose }
        }
        return worst
    }
}
