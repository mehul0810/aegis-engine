import AegisCore
import AegisMetal
import Dispatch
import Foundation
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

    enum Motion: Int, CaseIterable { case idle, walk, stop, turn, start, sidestep }
    static let x: V = [1, 0, 0], y: V = [0, 1, 0], z: V = [0, 0, 1]
    enum Course: String { case legacy, level, ramp, stairs }
    let grip: RigGrip?
    private(set) var cup: RigCup?
    let course: Course
    var extended: Bool { course != .legacy }
    var end: Int { extended ? 576 : 480 }
    var tilt: simd_quatf {
        simd_quatf(angle: course == .ramp ? -atan(0.08) : 0, axis: Self.x)
    }
    static let delta = 1.0 / 60
    let rig: Skeleton
    let body: SkeletalBody
    let usesPackedBody: Bool
    let weightShift: Bool
    let swingWindow: SkeletalBody.SwingWindow
    private(set) var pelvisShift = V.zero
    private(set) var rejectedShift = false
    let performance: FacialPerformance?
    let faceCues: [SIMD3<Float>]
    private(set) var neighbor: RigNeighbor?
    private(set) var secondary: RigSecondary?
    var surfaces: RigMovingSurfaces?
    var renderPose: Skeleton.Pose { surfaces?.pose ?? pose }
    let keyCount: Int
    let transferMS: Double
    let curb: Bool
    static let edge: Float = 0.90
    static let rise: Float = 0.10
    static let palmOffset = V(0,-0.09,0.018)

    /// Authored weights for the two diagnostic proportions only. The paired
    /// limb centers follow this rig's rest lengths, including retargeting.
    static func diagnosticBody(_ rig: Skeleton, grip: RigGrip?) throws -> SkeletalBody {
        var masses = [SkeletalBody.Segment]()
        var landmarks = [SkeletalBody.Landmark]()
        for bone in Bone.allCases {
            let id = UInt32(bone.rawValue)
            func mass(_ kg: Double, _ center: V) {
                masses.append(.init(jointID: id, kilograms: kg, localCenter: center))
            }
            func midpoint(_ child: Bone) -> V { rig.joints[child.rawValue].restLocal.translation * 0.5 }
            switch bone {
            case .base: continue
            case .hips: mass(10, midpoint(.chest))
            case .chest: mass(24, midpoint(.head))
            case .head: mass(6, [0, 0.08, 0])
            case .leftHip, .rightHip: mass(7, midpoint(bone == .leftHip ? .leftKnee : .rightKnee))
            case .leftKnee, .rightKnee: mass(3, midpoint(bone == .leftKnee ? .leftAnkle : .rightAnkle))
            case .leftAnkle, .rightAnkle:
                mass(1, [0, -0.04, 0.042])
                landmarks.append(.init(id: id, jointID: id, localPoint: [0, -0.08, 0], localAxis: Self.y))
            case .leftShoulder, .rightShoulder:
                mass(2, midpoint(bone == .leftShoulder ? .leftElbow : .rightElbow))
            case .leftElbow, .rightElbow:
                mass(1.5, midpoint(bone == .leftElbow ? .leftHand : .rightHand))
            case .leftHand, .rightHand:
                mass(0.5, Self.palmOffset * 0.5)
                landmarks.append(.init(id: id, jointID: id, localPoint: bone == .rightHand ? (grip?.palm ?? Self.palmOffset) : Self.palmOffset, localAxis: [0, 0, 1]))
            }
        }
        let limits = try grip?.opposed == true ? RigGrip.thumbLimits() : []
        guard let binding = SkeletalBody(version: 1, skeletonID: rig.id, skeleton: rig, source: .authored,
                                        kilograms: 70, segments: masses, landmarks: landmarks, jointLimits: limits)
        else { throw RenderError.badCommand("Invalid diagnostic body") }
        return binding
    }
    var hands: [Bone] { course == .stairs ? [.rightHand, .leftHand] : [.rightHand] }

    var gripCenter: V {
        cup?.target(sampleTime) ?? grip?.center(sampleTime, ground: ground(1.8)) ?? .zero
    }

    func handTarget(_ hand: Bone) -> V {
        let level = ground(1.8)
        if grip != nil {
            return gripCenter + palmOrientation(hand).act([RigGrip.half,0,0])
        }
        switch course {
        case .legacy: return [0.50, 1.36, 1.48]
        case .level: return [0.50, 1.26 + level, 1.48]
        case .ramp: return [0.42, 1.08 + level, 1.51]
        case .stairs: return [0.50, 1.28 + level, 1.80 + (hand == .rightHand ? -0.25 : 0.25)]
        }
    }

    func palmOrientation(_ hand: Bone) -> simd_quatf {
        if let grip { return grip.orientation(cup == nil ? sampleTime : 0) }
        let base = simd_quatf(angle: heading, axis: Self.y) * simd_quatf(angle: -.pi / 2, axis: Self.x)
        let roll: Float
        switch course {
        case .legacy: return base
        case .level: roll = .pi / 2
        case .ramp: roll = 0
        case .stairs: roll = hand == .rightHand ? .pi / 2 : -.pi / 2
        }
        return simd_quatf(angle: roll, axis: Self.x) * base
    }

    func ground(_ z: Float) -> Float {
        if course == .ramp { return 0.08 * z }
        if course == .stairs && z >= 1.26 { return 2 * Self.rise }
        return curb && z >= Self.edge ? Self.rise : 0
    }

    var elevation: Float {
        if course == .ramp { return ground(travel) }
        guard curb else { return 0 }
        let second = course == .stairs ? Self.ease((sampleTime - 158) / 32) : 0
        return Self.rise * (Self.ease((sampleTime - 126) / 32) + second)
    }
    private(set) var reaction: RigReaction?
    var sourcePose: Skeleton.Pose { player.pose }
    /// Exercise durable player state on this lab's actual admitted rig and clips.
    func verifyPlaybackCheckpoint() throws {
        guard player.isTransitioning,
              let budget = SkeletalPlaybackCheckpointBudget(maximumBytes: 64 * 1024,
                maximumJoints: rig.joints.count, maximumClips: 6, maximumKeyframes: keyCount,
                maximumIdentityJointVisits: rig.joints.count * 7) else { throw RenderError.resources }
        let bytes = try player.checkpoint(contentID: 0x52494731, tick: UInt64(tick), budget: budget)
        var restored = player, expected = player
        guard restored.play(0, fadeSeconds: 0) else { throw RenderError.resources }
        try restored.restoreCheckpoint(bytes, contentID: 0x52494731, tick: UInt64(tick), budget: budget)
        guard restored.pose.locals == player.pose.locals,
              let a = rig.skinningMatrices(for: player.pose), let b = rig.skinningMatrices(for: restored.pose),
              zip(a, b).allSatisfy({ pair in pair.0.columns.0 == pair.1.columns.0 && pair.0.columns.1 == pair.1.columns.1
                                  && pair.0.columns.2 == pair.1.columns.2 && pair.0.columns.3 == pair.1.columns.3 }),
              expected.advance(seconds: 0.04), restored.advance(seconds: 0.04),
              expected.pose.locals == restored.pose.locals else { throw RenderError.resources }
    }
    var walkTime: Double? { player.index == Motion.walk.rawValue ? player.timeSeconds : nil }
    private var player: SkeletalClipPlayer
    private(set) var tick = 0
    private var fraction: Float = 0
    var sampleTime: Float { Float(tick) + fraction }
    var strideError: Double {
        guard extended, player.index == Motion.walk.rawValue else { return 0 }
        let phase = player.timeSeconds / (64 * Self.delta)
        let expected = 0.5 + (Double(travel) - 0.18) / 0.72
        let difference = phase - expected
        return abs(difference - difference.rounded()) * 0.72
    }
    private(set) var pose: Skeleton.Pose
    private(set) var feet: [Foot] = []
    private(set) var digitSolveMS: Double = 0
    private(set) var uncorrected: Skeleton.Pose

    static func clip(_ motion: Motion, rig: Skeleton) throws -> SkeletalClip {
        let duration: Double
        switch motion {
        case .idle: duration = 3.2
        case .walk, .turn, .sidestep: duration = 64 * delta
        case .start: duration = 32 * delta
        case .stop: duration = 30 * delta
        }
        var tracks: [SkeletalClip.Track] = []
        for bone in Bone.allCases where bone != .base {
            let keys: [SkeletalClip.Keyframe] = try (0...12).map { i in
                let unit = Float(i) / 12
                let a = (i == 12 ? 0 : unit) * 2 * Float.pi
                let launch: Float = motion == .start ? sin(unit * .pi) : 0
                let shift: Float = motion == .sidestep ? sin(a) : 0
                let swing: Float = motion == .walk ? cos(a) : (motion == .start ? -Self.ease(unit) : 0)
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
                    p.x -= 0.034 * launch + 0.038 * shift
                    p.y -= 0.031 * launch + 0.033 * abs(shift)
                    q = simd_quatf(angle: 0.085 * swing, axis: y)
                case .chest:
                    q = simd_quatf(angle: -0.19 * swing + 0.17 * twist, axis: y)
                        * simd_quatf(angle: 0.035 + 0.025 * breath + 0.07 * settle + 0.06 * launch, axis: x)
                        * simd_quatf(angle: -0.05 * shift, axis: z)
                case .head:
                    q = simd_quatf(angle: 0.10 * swing + 0.19 * twist, axis: y)
                        * simd_quatf(angle: -0.03 - 0.02 * breath, axis: x)
                case .leftShoulder, .rightShoulder:
                    let side: Float = bone == .rightShoulder ? 1 : -1
                    q = simd_quatf(angle: 0.13 - side * (0.36 * swing + 0.095 * twist) - 0.08 * settle, axis: x)
                    // A redundant identity product changes signed zero in
                    // the original serialized walk's X-axis rotations.
                    if motion == .sidestep { q = q * simd_quatf(angle: side * 0.12 * abs(shift), axis: z) }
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

    static func skeleton(longLegs: Bool = false, performance: Bool = false, secondary: Bool = false, grip: RigGrip? = nil) throws -> Skeleton {
        var joints = try Bone.allCases.map { bone -> Skeleton.Joint in
            var offset = bone.bind.1
            if longLegs {
                switch bone {
                case .hips, .leftKnee, .rightKnee, .leftAnkle, .rightAnkle: offset.y *= 1.05
                default: break
                }
            }
            guard let local = Skeleton.Transform(translation: offset) else { throw RenderError.resources }
            return .init(id: UInt32(bone.rawValue), parentIndex: bone.bind.0?.rawValue, restLocal: local)
        }
        if performance {
            guard let rest = Skeleton.Transform() else { throw RenderError.resources }
            for joint in RigExpression.allCases {
                guard joint.rawValue == joints.count else { throw RenderError.resources }
                joints.append(.init(id: UInt32(joint.rawValue), parentIndex: Bone.head.rawValue, restLocal: rest))
            }
        }
        if secondary {
            guard let rest = Skeleton.Transform() else { throw RenderError.resources }
            for joint in RigSecondary.Joint.allCases {
                guard joint.rawValue == joints.count else { throw RenderError.resources }
                joints.append(.init(id: UInt32(joint.rawValue), parentIndex: joint.parent.rawValue, restLocal: rest))
            }
        }
        try grip?.append(to: &joints)
        let id: UInt64 = (longLegs ? 14081 : 14080) + (secondary ? 4 : (performance ? 2 : 0))
        guard let skeleton = Skeleton(id: grip?.skeletonID ?? id, joints: joints,
                                      maximumJoints: grip?.opposed == true ? 26 : 24) else { throw RenderError.resources }
        return skeleton
    }

    static func transfer(_ original: SkeletalClip, to destination: Skeleton) throws -> SkeletalClip {
        guard let transferred = original.retargeted(to: destination, maximumJoints: 24, maximumKeyframes: 256)
        else { throw RenderError.badCommand("Incompatible body proportions") }
        return transferred
    }

    init(curb: Bool, course: Course, longLegs: Bool, reaction: Bool = false,
         performance: Bool, phonemes: Bool, secondary: Bool, face: RigFace? = nil, fixed: Bool, social: Bool = false, grip: RigGrip? = nil,
         cup: Bool = false, walk: SkeletalClip? = nil, packedBody: SkeletalBody? = nil,
         weightShift: Bool = false, doubleSupport: Bool = false) throws {
        guard let window = SkeletalBody.SwingWindow(duration: 32, liftOff: doubleSupport ? 3 : 0,
                                                     touchdown: doubleSupport ? 29 : 32)
        else { throw RenderError.resources }
        self.swingWindow = window
        self.weightShift = weightShift
        self.curb = curb
        self.course = course
        self.grip = grip
        if cup {
            guard grip != nil, course == .level else { throw RenderError.resources }
            self.cup = try RigCup(ground: curb ? Self.rise : 0)
        }
        self.performance = try performance ? RigExpression.take(phonemes: phonemes, seal: face != nil) : nil
        if let face, let take = self.performance {
            faceCues = try face.cues(take: take, through: course == .legacy ? 480 : 576)
        } else {
            faceCues = []
        }
        self.neighbor = try social ? RigNeighbor() : nil
        self.secondary = try secondary ? RigSecondary(fixed: fixed) : nil
        let skeleton = try Self.skeleton(performance: performance, secondary: secondary, grip: grip)
        let destination = try Self.skeleton(longLegs: longLegs, performance: performance, secondary: secondary, grip: grip)
        // V1 supplies a source take. A V2 take must already be cooked for
        // the destination. Never transfer a source body's mass or landmarks.
        let expected = try Self.diagnosticBody(destination, grip: grip)
        if let mismatch = packedBody?.mismatch(from: expected, centerToleranceMetres: 0.010001) {
            throw RenderError.badCommand("Incompatible walk body (\(mismatch))")
        }
        let cookedWalk = packedBody != nil && longLegs
        let originals = try Motion.allCases.prefix(course == .legacy ? 4 : 6).map { motion in
            if motion == .walk, let walk {
                // Landmarks and timing belong to this take. A matching ID and
                // key count do not rule out a scaled limb late in the clip.
                let original = try Self.clip(.walk, rig: skeleton)
                let source = try cookedWalk ? Self.transfer(original, to: destination) : original
                guard walk.durationSeconds == source.durationSeconds, walk.matches(cookedWalk ? destination : skeleton),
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
        let transferStart = DispatchTime.now().uptimeNanoseconds
        let clips = try originals.map { original in
            guard longLegs, !original.matches(destination) else { return original }
            return try Self.transfer(original, to: destination)
        }
        transferMS = longLegs ? Double(DispatchTime.now().uptimeNanoseconds - transferStart) / 1e6 : 0
        guard let playback = SkeletalClipPlayer(skeleton: destination, clips: clips,
                                                maximumClips: 6, maximumKeyframes: course == .legacy ? 1024 : 2048) else { throw RenderError.resources }
        keyCount = clips.reduce(0) { $0 + $1.keyframeCount }
        rig = destination
        usesPackedBody = packedBody != nil
        body = packedBody ?? expected
        player = playback
        pose = playback.pose
        uncorrected = playback.pose
        if reaction {
            let height = ground(1.8) + (longLegs ? 1.48 : 1.435)
            self.reaction = try RigReaction(shoulder: [0,height,1.8], window: window)
        }
        try evaluate()
    }

    static func ease(_ x: Float) -> Float {
        let t = min(1, max(0, x))
        return t * t * (3 - 2 * t)
    }

    struct Foot {
        let ankle: Bone
        let target: V
        let orientation: simd_quatf
        let swingPhase: Float
        var planted: Bool { swingPhase == 0 }
    }

    var travel: Float {
        let u = min(6, max(0, (sampleTime - 30) / 32))
        let distance = u < 1 ? u * u / 2 : (u > 5 ? 5 - (6-u)*(6-u)/2 : u - 0.5)
        return distance * 0.36 - (extended ? 0.24 * Self.ease((sampleTime - 480) / 64) : 0)
    }

    private static let pivotTick = 246
    var heading: Float { Self.ease((sampleTime - Float(Self.pivotTick)) / 64) * .pi / 2 }

    // Look into the turn during double support. Hand off to the authored
    // chest and neck twist by mid-pivot, including fractional replay samples.
    private var turnLook: Float {
        guard extended else { return 0 }
        let offset = sampleTime - Float(Self.pivotTick)
        return 0.20 * Self.ease((offset + 16) / 16) * (1 - Self.ease(offset / 32))
    }

    private func foot(right: Bool) throws -> Foot {
        func phase(from start: Int) throws -> Float {
            guard let value = swingWindow.phase(at: Double(sampleTime) - Double(start))
            else { throw RenderError.resources }
            return Float(value)
        }
        var forward: Float = 0, height: Float = 0, angle: Float = 0
        var swingPhase: Float = 0
        var lift: Float = 0
        for step in stride(from: right ? 0 : 1, to: 6, by: 2) {
            let phase = try phase(from: 30 + step * 32)
            let next = min(1.8, Float(step + 1) * 0.36)
            if phase <= 0 { break }
            if phase < 1 {
                // Lift before advancing the trailing toe across the riser.
                let delay: Float = (curb && step == 3) || (course == .stairs && step == 4) ? 0.29 : 0.06
                let rise = ground(next) - ground(forward)
                lift = 0.105 * pow(sin(.pi * phase), 2)
                height += rise * Self.ease(phase / 0.25)
                forward += (next - forward) * Self.ease((phase - delay) / (0.94 - delay))
                swingPhase = phase
                break
            }
            forward = next
            height = ground(next)
        }
        let turn = try phase(from: Self.pivotTick + (right ? 0 : 32))
        if turn > 0 {
            angle = Self.ease(turn) * .pi / 2
            lift = 0.07 * pow(sin(.pi * turn), 2)
            swingPhase = turn == 1 ? 0 : turn
        }
        let offset = simd_quatf(angle: angle, axis: Self.y).act([right ? 0.10 : -0.10, 0, 0])
        if sampleTime > 480 {
            let phase = try phase(from: right ? 480 : 512)
            forward -= 0.24 * Self.ease(phase)
            lift = 0.075 * pow(sin(.pi * phase), 2)
            swingPhase = phase == 1 ? 0 : phase
        }
        let rotation = simd_quatf(angle: angle, axis: Self.y)
        let orientation = course == .ramp ? tilt * rotation : rotation
        if course == .ramp {
            height = ground(forward + offset.z)
        }
        let target = offset + V(0, height + lift, forward) + tilt.act([0,0.08,0])
        return Foot(ankle: right ? .rightAnkle : .leftAnkle, target: target,
                    orientation: orientation, swingPhase: swingPhase)
    }

    // Fractional samples are made on a disposable copy. They can never feed
    // back into a subsequent fixed update.
    mutating func step(fraction: Double = 1) throws {
        guard self.fraction == 0, fraction > 0, fraction <= 1 else { throw RenderError.resources }
        guard tick < end else { return }
        let next: Motion?
        switch tick {
        case 30: next = extended ? .start : .walk
        case 62 where extended: next = .walk
        case 480: next = .sidestep
        case 544: next = .idle
        case 190: next = .stop
        case 220: next = .idle
        case Self.pivotTick: next = .turn
        case 310: next = extended ? .stop : .idle
        case 334 where extended: next = .idle
        default: next = nil
        }
        if let next, !player.play(next.rawValue, at: next == .walk && extended ? 32 * Self.delta : 0,
                                  wrap: next == .idle || next == .walk ? .loop : .clamp,
                                  fadeSeconds: 0.18) { throw RenderError.resources }
        let before = travel, priorHeading = heading, priorTick = tick
        if fraction == 1 { tick += 1 } else { self.fraction = Float(fraction) }
        if fraction == 1 {
            try reaction?.accept(tick)
            try cup?.accept(tick)
        }
        let dt = Self.delta * fraction
        if var other = neighbor {
            try other.step(tick: priorTick + 1, from: before, to: travel, fraction: fraction)
            neighbor = other
        }
        if var control = secondary {
            try control.step(sampleTime: sampleTime, heading: heading, travel: travel, height: elevation,
                             speed: (travel-before)/Float(dt), yawRate: (heading-priorHeading)/Float(dt),
                             seconds: Float(dt))
            secondary = control
        }
        if extended && player.index == Motion.walk.rawValue {
            guard player.advance(seconds: dt, distanceMetres: Double(abs(travel - before)), metresPerCycle: 0.72)
            else { throw RenderError.resources }
        } else if !player.advance(seconds: dt) { throw RenderError.resources }
        try evaluate()
        if let secondary {
            try surfaces?.advance(body: pose, seconds: dt, reduced: secondary.reduced)
        }
    }

    mutating func interruptCup(_ reason: RigCup.Interruption) {
        if reason == .displaced {
            cup?.displace()
        } else {
            cup?.interrupt(reason, at: tick, pose: pose)
        }
    }

    /// Rebuild this one diagnostic take from its fixed inputs before installing
    /// the saved reaction. This is not a general skeletal motion snapshot.
    static func restoreReactionFixture(_ data: Data) throws -> RigMotion {
        var fixture = try RigMotion(curb: true, course: .level, longLegs: false, reaction: true,
                                    performance: false, phonemes: false, secondary: false, fixed: false)
        guard var savedReaction = fixture.reaction else { throw RenderError.resources }
        let tick = try savedReaction.restoreCheckpoint(data)
        for _ in 0..<tick { try fixture.step() }
        guard let replayed = fixture.reaction,
              replayed.delivered == savedReaction.delivered,
              replayed.activated == savedReaction.activated,
              try replayed.checkpoint(at: tick) == data else { throw RenderError.resources }
        fixture.reaction = savedReaction
        return fixture
    }

    func handContacts() throws -> [SkeletalBody.Contact] {
        let yaw = simd_quatf(angle: heading, axis: Self.y)
        return try hands.map { hand in
            let bend = yaw.act(V(hand == .rightHand ? 0.45 : -0.45,-1,0))
            guard let contact = SkeletalBody.Contact(landmarkID: UInt32(hand.rawValue),
                target: handTarget(hand), orientationXYZW: palmOrientation(hand).vector, bendDirection: bend)
            else { throw RenderError.badCommand("Invalid palm target") }
            return contact
        }
    }

    private mutating func evaluate() throws {
        let yaw = simd_quatf(angle: heading, axis: Self.y)
        var locals = player.pose.locals
        if let performance {
            // The lab uses 800 PCM frames per accepted tick. No playback device is required.
            let value = fraction == 0
                ? performance.sample(audioFrame: UInt64(tick) * 800, sampleRate: 48_000, ticksPerSecond: 60)
                : performance.sample(at: Double(sampleTime))
            guard let sample = value else { throw RenderError.resources }
            var cue: V?
            if !faceCues.isEmpty {
                guard faceCues.indices.contains(tick) else { throw RenderError.resources }
                let next = faceCues[min(tick+1, faceCues.count-1)]
                cue = faceCues[tick] + (next-faceCues[tick])*fraction
            }
            try RigExpression.apply(sample, cue: cue, to: &locals)
        }
        let look = turnLook + (neighbor?.glance ?? 0)
        if look != 0 {
            let i = Bone.head.rawValue, original = locals[i]
            let glance = simd_quatf(angle: look, axis: Self.y) * simd_quatf(vector: original.rotationXYZW)
            guard let pose = Skeleton.Transform(translation: original.translation, rotationXYZW: glance.vector)
            else { throw RenderError.resources }
            locals[i] = pose
        }
        try secondary?.apply(to: &locals)
        if let roll = reaction?.roll(at: sampleTime), roll != 0 {
            let chest = Bone.chest.rawValue
            let source = locals[chest]
            let rotation = simd_quatf(angle: roll, axis: Self.z) * simd_quatf(vector: source.rotationXYZW)
            guard let bent = Skeleton.Transform(translation: source.translation, rotationXYZW: rotation.vector)
            else { throw RenderError.resources }
            locals[chest] = bent
        }
        // Leave room for a downhill stance and for lateral transfer.
        if extended {
            let hip = Bone.hips.rawValue
            let source = locals[hip]
            // Keeping the downhill boot planted longer needs an additional
            // millimetre of knee flexion clearance on the ramp.
            let rampDrop: Float = swingWindow.liftOff > 0 ? 0.023 : 0.022
            let drop: Float = course == .ramp ? rampDrop : 0.012
            guard let compensated = Skeleton.Transform(translation: source.translation - Self.y * drop,
                                                       rotationXYZW: source.rotationXYZW) else { throw RenderError.resources }
            locals[hip] = compensated
        }
        guard let root = Skeleton.Transform(translation: [0, elevation, travel], rotationXYZW: yaw.vector) else {
            throw RenderError.resources
        }
        locals[0] = root
        guard var fitted = rig.pose(localTransforms: locals) else { throw RenderError.resources }
        if let grip {
            fitted = try grip.relax(fitted, body: body, tick: sampleTime)
            locals = fitted.locals
        }
        uncorrected = fitted
        feet = try [foot(right: false), foot(right: true)]
        for foot in feet {
            guard let adjusted = rig.fitting(fitted, tip: foot.ankle.rawValue, to: foot.target,
                                            bendDirection: yaw.act(Self.z),
                                            tipOrientation: foot.orientation.vector)
            else { throw RenderError.badCommand("Leg fit failed") }
            fitted = adjusted
        }
        pelvisShift = .zero
        rejectedShift = false
        if weightShift, let swing = feet.first(where: { !$0.planted }),
           let stance = feet.first(where: { $0.planted }) {
            // Measure the fitted stance, then solve once more from the authored
            // pose. Never accumulate the correction across ticks or move root.
            let center = stance.target + stance.orientation.act([0,-0.08,0.042])
            let hip = Bone.hips.rawValue
            let source = locals[hip]
            // The pivot and sidestep already transfer weight across the pelvis.
            // Measure the blended take rather than assuming full clip weight.
            let lateral = player.index == Motion.sidestep.rawValue || player.index == Motion.turn.rawValue
                ? source.translation.x - rig.joints[hip].restLocal.translation.x : 0
            guard let request = body.sample(fitted)?.weightShift(toward: center, swingPhase: swing.swingPhase,
                maximumMetres: 0.045, authoredOffset: yaw.act(Self.x * lateral))
            else { throw RenderError.badCommand("Invalid weight transfer") }
            // The shorter walking swing compresses the corrective pulse.
            // The pivot and sidestep already credit their authored lateral travel.
            let shift = sampleTime < Float(Self.pivotTick)
                ? request * Float(swingWindow.accelerationPreservingScale) : request
            guard let moved = Skeleton.Transform(translation: source.translation + yaw.inverse.act(shift),
                                                  rotationXYZW: source.rotationXYZW)
            else { throw RenderError.badCommand("Invalid weight transfer") }
            locals[hip] = moved
            guard let proposal = rig.pose(localTransforms: locals) else { throw RenderError.resources }
            let contacts = try feet.map { foot -> SkeletalBody.Contact in
                let sole = foot.target + foot.orientation.act([0,-0.08,0])
                guard let contact = SkeletalBody.Contact(landmarkID: UInt32(foot.ankle.rawValue),
                    target: sole, orientationXYZW: foot.orientation.vector, bendDirection: yaw.act(Self.z))
                else { throw RenderError.resources }
                return contact
            }
            // A two-bone solve can clamp at full extension. Keep the original
            // fit unless both the stance and swing sole still meet the take.
            if let corrected = body.fitting(proposal, contacts: contacts, positionToleranceMetres: 0.00001,
                                            angleToleranceRadians: 0.001) {
                fitted = corrected
                pelvisShift = shift
            } else {
                rejectedShift = true
            }
        }
        digitSolveMS = 0
        if cup?.release == nil, curb || extended, sampleTime > 335, sampleTime < 455 {
            let weight = Self.ease((sampleTime - 335) / 35) * Self.ease((455 - sampleTime) / 40)
            let contacts = try handContacts()
            if let holding = body.fitting(fitted, contacts: contacts, positionToleranceMetres: 0.003,
                                          angleToleranceRadians: 0.001) {
                guard let blend = rig.blendedPose(from: fitted, to: holding, weight: weight)
                else { throw RenderError.badCommand("Hand blend failed") }
                fitted = blend
            } else if cup?.displaced == true {
                // The proposal failed. Drop ownership before publishing the frame.
                cup?.interrupt(.displaced, at: tick - 1, pose: pose)
            } else {
                throw RenderError.badCommand("Hand fit failed")
            }
        }
        if let release = cup?.release {
            let weight = 1 - Self.ease((sampleTime-Float(release.start))/24)
            guard let recovered = rig.blendedPose(from: fitted, to: release.pose,
                                                   subtreeRoot: Bone.rightShoulder.rawValue, weight: weight)
            else { throw RenderError.resources }
            fitted = recovered
        } else if let grip, grip.closure(sampleTime) > 0 {
            let start = DispatchTime.now().uptimeNanoseconds
            fitted = try grip.close(fitted, rig: rig, tick: sampleTime)
            digitSolveMS = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
        }
        if usesPackedBody || grip?.opposed == true, body.sample(fitted) == nil {
            throw RenderError.badCommand("Body constraint failed")
        }
        pose = fitted
    }
}
