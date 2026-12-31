import AegisCore
import Foundation
import simd

/// A short, seekable course. Only the authored destinations and timing live
/// here. The engine evaluates the swing and two-link reach for each fitted rig.
extension CharacterLabAsset {
    struct FootPlant {
        let point: V
        let yaw: Float
        let pitch: Float
        let planted: Bool
    }

    var motorStepsCM: [(front: Float, top: Float)] { [(151, 12), (195, 24)] }

    var motorHandleCM: V {
        let reach = simd_distance(joints[8], joints[9]) + simd_distance(joints[9], joints[10])
        return joints[8] + V(3, -0.33 * reach, 0.91 * reach)
    }

    private func easeMotor(_ t: Float) -> Float {
        let u = max(0, min(1, t))
        return u * u * (3 - 2 * u)
    }

    private typealias Step = (lift: Double, land: Double, end: V, yaw: Float, clearance: Float)

    private func motorSteps(ankle: Int, scenario: CharacterLabScenario) -> (V, [Step]) {
        let left = ankle == 7
        let width = Float(left ? 10 : -10) * height / 175
        let steps: [Step]
        var point = V(width, 0, 0)
        switch scenario {
        case .movement:
            point.z = -50
            // Overlap the two faster swings to include an unsupported phase.
            if left {
                steps = [
                    (2, 14, [width, 0, -18], 0, 8),
                    (22, 32, [width, 0, 72], 0, 16),
                    (41, 52, [width, 12, 166], 0, 10),
                    (65, 77, [16, 24, 238], .pi / 4, 10),
                ]
            } else {
                steps = [
                    (14, 24, [width, 0, 22], 0, 9),
                    (30, 40, [width, 0, 122], 0, 16),
                    (53, 64, [width, 24, 210], 0, 12),
                    (78, 90, [2, 24, 252], .pi / 4, 7),
                ]
            }
        case .conversation:
            // Six alternating level steps, with a double-support hold at either end.
            point.z = -150
            if left {
                steps = [(6, 17, [width, 0, -120], 0, 6), (30, 41, [width, 0, -60], 0, 6),
                         (54, 65, [width, 0, 0], 0, 6)]
            } else {
                steps = [(18, 29, [width, 0, -90], 0, 6), (42, 53, [width, 0, -30], 0, 6),
                         (66, 77, [width, 0, 0], 0, 6)]
            }
        case .recovery:
            if left {
                steps = [(20, 31, [width + 6, 0, 37], 0, 10)]
            } else {
                steps = [(39, 57, [width, 0, 37], 0, 6)]
            }
        default:
            steps = []
        }
        return (point, steps)
    }

    func motorPlant(_ tick: Int, ankle: Int, scenario: CharacterLabScenario) throws -> FootPlant {
        var (point, steps) = motorSteps(ankle: ankle, scenario: scenario)
        var yaw: Float = 0
        for step in steps {
            if Double(tick) <= step.lift { break }
            if Double(tick) >= step.land {
                point = step.end
                yaw = step.yaw
                continue
            }
            // Keep the forward speed on this course but give the knee longer to lift.
            guard let timing = SkeletalBody.SwingWindow.StepTiming(ascentApexPhase: 0.55, travelDelay: 0.2),
                let window = SkeletalBody.SwingWindow(duration: 96, liftOff: step.lift, touchdown: step.land),
                let phase = window.phase(at: Double(tick)),
                let sample = window.footTarget(at: Double(tick), from: point / 100, to: step.end / 100,
                                              clearanceMetres: step.clearance / 100, timing: timing)
            else { throw Failure.invalidPose }
            var pitch: Float = 0
            if step.end.y > point.y {
                guard let angle = timing.footPitch(atPhase: phase, toeLiftRadians: 7 * .pi / 180,
                                                   toeDipRadians: 2.5 * .pi / 180)
                else { throw Failure.invalidPose }
                pitch = angle
            }
            return FootPlant(point: sample * 100, yaw: yaw + (step.yaw - yaw) * easeMotor(Float(phase)),
                             pitch: pitch, planted: false)
        }
        return FootPlant(point: point, yaw: yaw, pitch: 0, planted: true)
    }

    /// The support interval comes from the other shoe's actual schedule,
    /// including the overlapping swings during the running section.
    private func transferCM(frame: Int, left: FootPlant, right: FootPlant,
                            neutral: Skeleton.Pose) throws -> V {
        let time = Double(frame)
        let stance = left.planted ? left : right
        let support = motorSteps(ankle: left.planted ? 7 : 17, scenario: .movement).1
        let swing = motorSteps(ankle: left.planted ? 17 : 7, scenario: .movement).1
        guard let body = motorBody,
              let metric = body.skeleton.pose(localTransforms: try neutral.locals.map(Self.metres)),
              let sample = body.sample(metric) else { throw Failure.invalidPose }
        let lateral = simd_quatf(angle: stance.yaw, axis: [0,1,0]).act(V(1, 0, 0))
        let distance = simd_dot(SIMD3<Double>(stance.point) / 100 - sample.centerOfMass, SIMD3<Double>(lateral))
        // Leave 0.01 mm for rounding when adding the shift to centimetre coordinates.
        guard let step = swing.first(where: { $0.lift < time && time < $0.land }),
              let window = SkeletalBody.SwingWindow(duration: 96, liftOff: step.lift, touchdown: step.land),
              let shift = window.lateralTransfer(at: time,
                stanceStart: support.last(where: { $0.land <= time })?.land ?? 0,
                stanceEnd: support.first(where: { $0.lift >= time })?.lift ?? 96,
                lateralDistanceMetres: distance, maximumMetres: 0.01999)
        else { throw Failure.invalidPose }
        return lateral * Float(shift * 100)
    }

    func motorPose(tick: Int, scenario: CharacterLabScenario, transfer: Bool = true, departing: Bool = false,
                   swingAllowance: Float = 0) throws -> Skeleton.Pose {
        let frame = ((tick % 96) + 96) % 96
        func plant(_ ankle: Int) throws -> FootPlant {
            let foot = try motorPlant(frame, ankle: ankle, scenario: scenario)
            guard departing && scenario == .conversation else { return foot }
            var point = foot.point
            // Move each foot along its own path so the planted foot stays put.
            point.z += 150
            point.x -= 26 * easeMotor(point.z / 55)
            return FootPlant(point: point, yaw: foot.yaw, pitch: foot.pitch, planted: foot.planted)
        }
        let left = try plant(7), right = try plant(17)
        var correction = V.zero
        if scenario == .movement && transfer && left.planted != right.planted {
            let neutral = try fittedMotorPose(frame: frame, scenario: scenario, left: left, right: right,
                                              correction: .zero, swingAllowance: swingAllowance)
            correction = try transferCM(frame: frame, left: left, right: right, neutral: neutral)
        }
        return try fittedMotorPose(frame: frame, scenario: scenario, left: left, right: right,
                                   correction: correction, swingAllowance: swingAllowance)
    }

    private func fittedMotorPose(frame: Int, scenario: CharacterLabScenario, left: FootPlant,
                                 right: FootPlant, correction: V, swingAllowance: Float) throws -> Skeleton.Pose {
        let t = Float(frame)
        let scale = height / 175
        func ramp(_ start: Float, _ end: Float) -> Float { easeMotor((t - start) / (end - start)) }
        let reach = scenario == .interaction ? ramp(5, 30) * (1 - ramp(62, 89)) : 0
        let brace = scenario == .recovery ? ramp(10, 26) * (1 - ramp(32, 65)) : 0
        let flex = scenario == .anatomy ? ramp(6, 40) * (1 - ramp(53, 90)) : 0
        let turn: Float = scenario == .movement ? ramp(64, 89) * (.pi / 4) : 0
        let y = V(0, 1, 0), x = V(1, 0, 0)
        let heading = simd_quatf(angle: turn, axis: y)
        let stride = heading.inverse.act(left.point - right.point).z / 50
        var root = joints[0]
        if scenario == .movement {
            let feet = (left.point + right.point) / 2
            root.x += 9 * ramp(64, 90) + 0.18 * (right.point.y - left.point.y)
            root.z += feet.z
            root.y += 12 * (ramp(53, 64) + ramp(65, 77))
        } else if scenario == .conversation {
            root.z += (left.point.z + right.point.z) * 0.5
            root.x += (left.point.x + right.point.x) * 0.5
            root.x += 1.5 * sin((t - 6) * .pi / 12) * ramp(6, 12) * (1 - ramp(72, 78))
        } else if scenario == .recovery {
            root.z += 37 * ramp(10, 56) + 11 * brace
            root.x += 3 * ramp(18, 50)
        }
        root += V(2 * reach, -scale * (1.5 + 19 * flex + 16 * brace), 3 * reach - 7 * flex)
        root += correction
        var locals = rig.restPose.locals
        func rotate(_ i: Int, _ q: simd_quatf, at translation: V? = nil) throws {
            guard let value = Skeleton.Transform(translation: translation ?? locals[i].translation, rotationXYZW: q.vector)
            else { throw Failure.invalidPose }
            locals[i] = value
        }
        let pelvis = heading * simd_quatf(angle: -0.082 * stride, axis: y)
        try rotate(0, pelvis, at: root)
        try rotate(1, simd_quatf(angle: 0.31 * brace + 0.19 * flex + 0.07 * reach, axis: x))
        try rotate(2, simd_quatf(angle: 0.15 * stride - 0.13 * reach + 0.22 * flex, axis: y)
                     * simd_quatf(angle: 0.23 * brace + 0.015 * sin(t * .pi / 48), axis: x))
        try rotate(3, simd_quatf(angle: -0.25 * brace - 0.14 * flex, axis: x))
        try rotate(4, simd_quatf(angle: 0.16 * reach - 0.15 * flex, axis: y))
        guard var pose = rig.pose(localTransforms: locals) else { throw Failure.invalidPose }
        var drop: Float = 0
        for (tip, foot) in [(7, left), (17, right)] {
            let target = foot.point + y * joints[tip].y
            guard let needed = rig.requiredDrop(for: pose, tip: tip, target: target, reserve: 0.8)
            else { throw Failure.invalidPose }
            drop = max(drop, needed)
        }
        try rotate(0, pelvis, at: root - y * drop)
        guard let lowered = rig.pose(localTransforms: locals),
              let globals = rig.globalMatrices(for: lowered) else { throw Failure.invalidPose }
        pose = lowered
        for (tip, foot) in [(7, left), (17, right)] {
            let side: Float = tip == 7 ? 1 : -1
            let target = foot.point + y * joints[tip].y
            let shoulder = globals[tip + 1].columns.3
            let armLength = simd_distance(joints[tip + 1], joints[tip + 2])
                + simd_distance(joints[tip + 2], joints[tip + 3])
            let swing = V(side * (11 + swingAllowance + 27 * flex + 16 * brace), -48 + 36 * brace + 34 * flex,
                          7 - side * 21 * stride + 46 * brace + 20 * flex)
            let origin = V(shoulder.x, shoulder.y, shoulder.z)
            let wrist = origin + heading.act(simd_normalize(swing)) * (armLength * (0.95 - 0.21 * flex))
            // Rotate around the ankle after computing reach. A tilted sole
            // must not drag the leg or change the opposite foot's plant.
            let orientation = simd_quatf(angle: foot.yaw, axis: y) * simd_quatf(angle: foot.pitch, axis: x)
            guard let leg = rig.fitting(pose, tip: tip, to: target,
                                        bendDirection: heading.act([0.08 * side, 0, 1]),
                                        tipOrientation: orientation.vector),
                let arm = rig.fitting(leg, tip: tip + 3, to: wrist,
                                      bendDirection: heading.act([side * 0.33, -0.50, -1]))
            else { throw Failure.invalidPose }
            pose = arm
        }
        if reach > 0 {
            guard let motorPalm else { throw Failure.invalidPose }
            // Cant the hand out of the rail, leaving clearance for the
            // finger pads around the designated medial palm landmark.
            let palm = simd_quatf(angle: -0.72, axis: [0,0,1]) * simd_quatf(angle: -0.42, axis: x)
            // Approach along an outward arc so the swept hand clears the
            // cylinder while the elbow and wrist unwind together.
            let wrist = motorHandleCM + V(1.86 + 12 * (1 - reach), 0, 0) - palm.act(motorPalm)
            guard let grasp = rig.fitting(pose, tip: 10, to: wrist, bendDirection: [0.42, -1, -0.3],
                                          tipOrientation: palm.vector),
                let mixed = rig.blendedPose(from: pose, to: grasp, subtreeRoot: 8, weight: reach)
            else { throw Failure.invalidPose }
            pose = mixed
        }
        return pose
    }
}

extension CharacterLabAsset {
    /// Bind once to an actual skin vertex fully controlled by the left wrist.
    /// Sample the medial side of the palm, away from the cuff and fingertips.
    static func findMotorPalm(joints: [V], bindings: [(SceneRenderIdentifier, SkinBinding)]) throws -> V {
        var best: V?
        for (_, part) in bindings {
            let slot = part.mesh.materials[0].handle.rawValue
            guard slot == 1 || slot == 7 else { continue }
            for (vertex, row) in zip(part.mesh.vertices, part.influences) {
                let p = vertex.position - joints[10]
                guard (-8 ... -3).contains(p.y), (4...8).contains(p.z),
                      (0..<4).contains(where: { row.jointIndices[$0] == 10 && row.weights[$0] == 1 })
                else { continue }
                if p.x < (best?.x ?? .infinity) { best = p }
            }
        }
        guard let best else { throw Failure.invalidPose }
        return best
    }
}
