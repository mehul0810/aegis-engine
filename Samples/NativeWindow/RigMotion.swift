import AegisCore
import AegisMetal
import simd

/// Original Y-up diagnostic figure. The controller owns displacement, heading
/// and ground contacts. The four in-place clips supply the motion between them.
struct RigMotion {
    typealias V = SIMD3<Float>
    enum Bone: Int, CaseIterable {
        case base, hips, chest, head
        case leftHip, leftKnee, leftAnkle, rightHip, rightKnee, rightAnkle
        case leftShoulder, leftElbow, leftHand, rightShoulder, rightElbow, rightHand

        var bind: (Bone?, V) {
            switch self {
            case .base: (nil, .zero)
            case .hips: (.base, [0, 0.90, 0])
            case .chest: (.hips, [0, 0.21, 0])
            case .head: (.chest, [0, 0.42, 0])
            case .leftHip: (.hips, [-0.10, 0, 0])
            case .rightHip: (.hips, [0.10, 0, 0])
            case .leftKnee: (.leftHip, [0, -0.45, 0])
            case .rightKnee: (.rightHip, [0, -0.45, 0])
            case .leftAnkle: (.leftKnee, [0, -0.45, 0])
            case .rightAnkle: (.rightKnee, [0, -0.45, 0])
            case .leftShoulder: (.chest, [-0.219, 0.312, 0])
            case .rightShoulder: (.chest, [0.219, 0.312, 0])
            case .leftElbow: (.leftShoulder, [-0.04, -0.30, 0])
            case .rightElbow: (.rightShoulder, [0.04, -0.30, 0])
            case .leftHand: (.leftElbow, [0, -0.275, 0.035])
            case .rightHand: (.rightElbow, [0, -0.275, 0.035])
            }
        }
    }

    enum Motion: Int, CaseIterable { case idle, walk, stop, turn }
    static let x: V = [1, 0, 0], y: V = [0, 1, 0], z: V = [0, 0, 1]
    static let end = 480
    static let delta = 1.0 / 60
    let rig: Skeleton
    let keyCount: Int
    let curb: Bool
    static let edge: Float = 0.90
    static let rise: Float = 0.10
    static let palmOffset = V(0,-0.09,0.018)
    static let handTarget = V(0.50,1.36,1.48)

    func ground(_ z: Float) -> Float { curb && z >= Self.edge ? Self.rise : 0 }
    var elevation: Float { curb ? Self.rise * Self.ease((sampleTime - 126) / 32) : 0 }
    private var player: SkeletalClipPlayer
    private(set) var tick = 0
    private var fraction: Float = 0
    var sampleTime: Float { Float(tick) + fraction }
    private(set) var pose: Skeleton.Pose
    private(set) var feet: [Foot] = []
    private(set) var uncorrected: Skeleton.Pose

    static func clip(_ motion: Motion, rig: Skeleton) throws -> SkeletalClip {
        let duration: Double
        switch motion {
        case .idle: duration = 3.2
        case .walk, .turn: duration = 64 * delta
        case .stop: duration = 30 * delta
        }
        var tracks: [SkeletalClip.Track] = []
        for bone in Bone.allCases where bone != .base {
            let keys: [SkeletalClip.Keyframe] = try (0...12).map { i in
                let unit = Float(i) / 12
                let a = (i == 12 ? 0 : unit) * 2 * Float.pi
                let swing: Float = motion == .walk ? cos(a) : 0
                let twist: Float = motion == .turn ? sin(unit * .pi) : 0
                let settle: Float = motion == .stop ? sin(unit * .pi) : 0
                let breath: Float = motion == .idle ? sin(a) : 0
                var p = bone.bind.1
                var q = simd_quatf(real: 1, imag: .zero)
                switch bone {
                case .hips:
                    p.x += motion == .walk ? -0.033 * sin(a) : 0
                    // Keep the knees just short of locking at rest. Lower the
                    // centre of mass during weight transfer and deceleration.
                    p.y += (motion == .walk ? 0.044 : 0.065) + 0.004 * breath - 0.025 * settle
                    if motion == .turn { p.x -= 0.032 * sin(a) }
                    if motion == .walk { p.y -= 0.012 * cos(2 * a) }
                    q = simd_quatf(angle: 0.085 * swing, axis: y)
                case .chest:
                    q = simd_quatf(angle: -0.19 * swing + 0.17 * twist, axis: y)
                        * simd_quatf(angle: 0.035 + 0.025 * breath + 0.07 * settle, axis: x)
                case .head:
                    q = simd_quatf(angle: 0.10 * swing + 0.19 * twist, axis: y)
                        * simd_quatf(angle: -0.03 - 0.02 * breath, axis: x)
                case .leftShoulder, .rightShoulder:
                    let side: Float = bone == .rightShoulder ? 1 : -1
                    q = simd_quatf(angle: 0.13 - side * (0.36 * swing + 0.095 * twist) - 0.08 * settle, axis: x)
                case .leftElbow, .rightElbow:
                    q = simd_quatf(angle: -0.24 - 0.09 * abs(swing), axis: x)
                case .leftHip, .rightHip:
                    q = simd_quatf(angle: -0.26 + (bone == .rightHip ? 0.24 : -0.24) * swing, axis: x)
                case .leftKnee, .rightKnee:
                    q = simd_quatf(angle: 0.53 + 0.18 * (1 - abs(swing)), axis: x)
                default: break
                }
                guard let t = Skeleton.Transform(translation: p, rotationXYZW: q.vector) else { throw RenderError.resources }
                return .init(timeSeconds: duration * (Double(i) / 12), transform: t)
            }
            tracks.append(.init(jointIndex: bone.rawValue, keyframes: keys))
        }
        guard let clip = SkeletalClip(skeleton: rig, durationSeconds: duration, tracks: tracks, maximumKeyframes: 256)
        else { throw RenderError.badCommand("Invalid rig lab clip \(motion)") }
        return clip
    }

    static func skeleton() throws -> Skeleton {
        let joints = try Bone.allCases.map { bone -> Skeleton.Joint in
            guard let local = Skeleton.Transform(translation: bone.bind.1) else { throw RenderError.resources }
            return .init(id: UInt32(bone.rawValue), parentIndex: bone.bind.0?.rawValue, restLocal: local)
        }
        guard let skeleton = Skeleton(id: 14080, joints: joints, maximumJoints: 24) else { throw RenderError.resources }
        return skeleton
    }

    init(curb: Bool, walk: SkeletalClip? = nil) throws {
        self.curb = curb
        let skeleton = try Self.skeleton()
        let clips = try Motion.allCases.map { motion in
            if motion == .walk, let walk {
                // Landmarks and timing belong to this take. A matching ID and
                // key count do not rule out a scaled limb late in the clip.
                let source = try Self.clip(.walk, rig: skeleton)
                guard walk.durationSeconds == source.durationSeconds, walk.matches(skeleton),
                      walk.tracks.elementsEqual(source.tracks, by: { a, b in
                          a.jointIndex == b.jointIndex && a.keyframes.elementsEqual(b.keyframes, by: { x, y in
                              x.timeSeconds == y.timeSeconds && x.transform.translation == y.transform.translation
                                  && x.transform.scale == y.transform.scale
                                  && simd_distance(x.transform.rotationXYZW, y.transform.rotationXYZW) < 0.000002
                          })
                      }) else { throw RenderError.badCommand("Incompatible walk clip") }
                return walk
            }
            return try Self.clip(motion, rig: skeleton)
        }
        guard let playback = SkeletalClipPlayer(skeleton: skeleton, clips: clips,
                                                maximumClips: 4, maximumKeyframes: 1024) else { throw RenderError.resources }
        keyCount = clips.reduce(0) { $0 + $1.keyframeCount }
        rig = skeleton
        player = playback
        pose = playback.pose
        uncorrected = playback.pose
        try evaluate()
    }

    static func ease(_ x: Float) -> Float {
        let t = min(1, max(0, x))
        return t * t * (3 - 2 * t)
    }

    struct Foot {
        let ankle: Bone
        let target: V
        let angle: Float
        let planted: Bool
    }

    var travel: Float {
        let u = min(6, max(0, (sampleTime - 30) / 32))
        let distance = u < 1 ? u * u / 2 : (u > 5 ? 5 - (6-u)*(6-u)/2 : u - 0.5)
        return distance * 0.36
    }

    var heading: Float { Self.ease((sampleTime - 246) / 64) * .pi / 2 }

    private func foot(right: Bool) -> Foot {
        var forward: Float = 0, height: Float = 0, angle: Float = 0
        var planted = true
        for step in stride(from: right ? 0 : 1, to: 6, by: 2) {
            let phase = (sampleTime - 30 - Float(step * 32)) / 32
            let next = min(1.8, Float(step + 1) * 0.36)
            if phase <= 0 { break }
            if phase < 1 {
                // Lift before advancing the trailing toe across the riser.
                let delay: Float = curb && step == 3 ? 0.29 : 0.06
                let rise = ground(next) - ground(forward)
                height += rise * Self.ease(phase / 0.25) + 0.105 * pow(sin(.pi * phase), 2)
                forward += (next - forward) * Self.ease((phase - delay) / (0.94 - delay))
                planted = false
                break
            }
            forward = next
            height = ground(next)
        }
        let turn = min(1, max(0, (sampleTime - (right ? 246 : 278)) / 32))
        if turn > 0 {
            angle = Self.ease(turn) * .pi / 2
            height += 0.07 * pow(sin(.pi * turn), 2)
            planted = turn == 1
        }
        let offset = simd_quatf(angle: angle, axis: Self.y).act([right ? 0.10 : -0.10, 0, 0])
        return Foot(ankle: right ? .rightAnkle : .leftAnkle, target: offset + V(0, 0.08 + height, forward),
                    angle: angle, planted: planted)
    }

    // Fractional samples are made on a disposable copy. They can never feed
    // back into a subsequent fixed update.
    mutating func step(fraction: Double = 1) throws {
        guard self.fraction == 0, fraction > 0, fraction <= 1 else { throw RenderError.resources }
        guard tick < Self.end else { return }
        let next: Motion?
        switch tick {
        case 30: next = .walk
        case 190: next = .stop
        case 220, 310: next = .idle
        case 246: next = .turn
        default: next = nil
        }
        if let next, !player.play(next.rawValue, wrap: next == .idle || next == .walk ? .loop : .clamp,
                                  fadeSeconds: 0.18) { throw RenderError.resources }
        guard player.advance(seconds: Self.delta * fraction) else { throw RenderError.resources }
        if fraction == 1 { tick += 1 } else { self.fraction = Float(fraction) }
        try evaluate()
    }

    private mutating func evaluate() throws {
        let yaw = simd_quatf(angle: heading, axis: Self.y)
        var locals = player.pose.locals
        guard let root = Skeleton.Transform(translation: [0, elevation, travel], rotationXYZW: yaw.vector) else {
            throw RenderError.resources
        }
        locals[0] = root
        guard var fitted = rig.pose(localTransforms: locals) else { throw RenderError.resources }
        uncorrected = fitted
        feet = [foot(right: false), foot(right: true)]
        for foot in feet {
            guard let adjusted = rig.fitting(fitted, tip: foot.ankle.rawValue, to: foot.target,
                                            bendDirection: yaw.act(Self.z),
                                            tipOrientation: simd_quatf(angle: foot.angle, axis: Self.y).vector)
            else { throw RenderError.badCommand("Leg fit failed") }
            fitted = adjusted
        }
        if curb, sampleTime > 335, sampleTime < 455 {
            let orientation = yaw * simd_quatf(angle: -.pi / 2, axis: Self.x)
            let wrist = Self.handTarget - orientation.act(Self.palmOffset)
            let weight = Self.ease((sampleTime - 335) / 35) * Self.ease((455 - sampleTime) / 40)
            guard let holding = rig.fitting(fitted, tip: Bone.rightHand.rawValue, to: wrist,
                                             bendDirection: yaw.act([0.45,-1,0]), tipOrientation: orientation.vector),
                  let blend = rig.blendedPose(from: fitted, to: holding, weight: weight)
            else { throw RenderError.badCommand("Hand fit failed") }
            fitted = blend
        }
        pose = fitted
    }
}
