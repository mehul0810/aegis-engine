import AegisCore
import AegisMetal
import simd

/// Original level-course fixture. The vertical bar turns about an offset
/// spindle. Its near face touches the palm and its far face meets four pads.
struct RigGrip {
    enum Size: String { case small, large }
    let size: Size
    let opposed: Bool
    var skeletonID: UInt64 { (size == .small ? 14100 : 14101) + (opposed ? 2 : 0) }
    typealias V = SIMD3<Float>
    var scale: Float { size == .small ? 0.95 : 1.05 }
    var radius: Float { 0.0085 * scale }
    var palm: V { [-0.020,-0.088,0.018] }
    static let half: Float = 0.015
    static let start = RigMotion.Bone.allCases.count
    static let thumb = start + 8
    var thumbBase: V { [-0.010,-0.018,0.051*scale] }
    var thumbLink: V { [-0.040,-0.005,0] }
    var thumbPad: V { [-0.017,-0.030,0] }
    var thumbGoal: V { [-0.036,-0.073,thumbBase.z] }

    // The two authored hinges turn together for this handle geometry.
    static func thumbLimits() throws -> [SkeletalBody.JointLimit] {
        typealias Limit = SkeletalBody.JointLimit
        guard let pair = Limit.Coupling(parentRatio: 0.72, toleranceRadians: 0.02),
              let base = Limit(jointID: UInt32(thumb), localAxis: [0,0,1],
                               twistRadians: [-0.01,0.6], maximumSwingRadians: 0.01),
              let tip = Limit(jointID: UInt32(thumb+1), localAxis: [0,0,1],
                              twistRadians: [-0.01,1], maximumSwingRadians: 0.01, coupling: pair)
        else { throw RenderError.resources }
        return [base, tip]
    }
    static let axis = V(0,1,0)
    func base(_ i: Int) -> V { [0,-0.08,0.018 + (Float(i)-1.5)*0.020*scale] }
    func upper(_ i: Int) -> Float { [0.039,0.040,0.039,0.038][i] * scale }
    func lower(_ i: Int) -> Float { [0.032,0.035,0.033,0.030][i] * scale }
    func goal(_ i: Int) -> V { [-lower(i)-0.008,-0.103,base(i).z] }

    func append(to joints: inout [Skeleton.Joint]) throws {
        guard joints.count == Self.start else { throw RenderError.resources }
        for i in 0..<4 {
            let j = joints.count
            guard let a = Skeleton.Transform(translation: base(i)),
                  let b = Skeleton.Transform(translation: [0,-upper(i),0]) else { throw RenderError.resources }
            joints.append(.init(id: UInt32(j), parentIndex: RigMotion.Bone.rightHand.rawValue, restLocal: a))
            joints.append(.init(id: UInt32(j+1), parentIndex: j, restLocal: b))
        }
        if opposed {
            let j = Self.thumb
            guard joints.count == j, let a = Skeleton.Transform(translation: thumbBase),
                  let b = Skeleton.Transform(translation: thumbLink) else { throw RenderError.resources }
            joints.append(.init(id: UInt32(j), parentIndex: RigMotion.Bone.rightHand.rawValue, restLocal: a))
            joints.append(.init(id: UInt32(j+1), parentIndex: j, restLocal: b))
        }
    }

    func turn(_ t: Float) -> Float { RigMotion.ease((t-382)/21) * (.pi/9) }
    func center(_ t: Float, ground: Float) -> V {
        V(0.56,1.26+ground,1.48) + simd_quatf(angle: turn(t), axis: Self.axis).act([-0.06,0,0])
    }
    func orientation(_ t: Float) -> simd_quatf {
        simd_quatf(angle: .pi/2 + turn(t), axis: Self.axis) * simd_quatf(angle: -.pi/2, axis: [1,0,0])
    }
    func closure(_ t: Float) -> Float {
        RigMotion.ease((t-370)/12) * RigMotion.ease((415-t)/12)
    }

    // Fan the resting fingers and let the little finger curl farther.
    // Straighten before contact and wait for wrist clearance on release.
    func relax(_ pose: Skeleton.Pose, body: SkeletalBody, tick: Float) throws -> Skeleton.Pose {
        let weight = RigMotion.ease((360-tick)/25) + RigMotion.ease((tick-419)/11)
        guard weight > 0 else { return pose }
        // Briefly extend the index independently before opening for the bar.
        let point = RigMotion.ease((tick-316)/16) * RigMotion.ease((352-tick)/12)
        let curls = try (0..<4).map { i in
            let fan = (1.5-Float(i))*0.055*weight
            let relaxed = 0.28 - 0.065 * Float(i)
            let curl = (relaxed + point * ((i == 3 ? 0 : 0.43) - relaxed)) * weight
            guard let shape = SkeletalBody.DigitCurl(tipJointID: UInt32(Self.start + 2*i + 1),
                bendAxis: [0,0,1], bendsRadians: [-curl, -1.35*curl],
                spreadAxis: [1,0,0], spreadRadians: fan) else { throw RenderError.resources }
            return shape
        }
        guard let result = body.curlingDigits(pose, palmJointID: UInt32(RigMotion.Bone.rightHand.rawValue),
                                              curls: curls) else { throw RenderError.badCommand("Digit shape failed") }
        return result
    }

    func close(_ pose: Skeleton.Pose, rig: Skeleton, tick: Float) throws -> Skeleton.Pose {
        let weight = closure(tick)
        if weight == 0 { return pose }
        var targets = try (0..<4).map { i in
            guard let target = Skeleton.DigitContact(distal: Self.start+2*i+1, pad: [-radius,-lower(i),0],
                goal: goal(i), bendDirection: [1,0,0], maximumAngles: [0.6,1.65])
            else { throw RenderError.resources }
            // Bias the middle of each transition without changing either
            // endpoint. The index trails during curl and leads during opening.
            let bias = (1.5-Float(i))*0.36
            return (contact: target, weight: weight + bias*weight*(1-weight))
        }
        if opposed {
            guard let thumb = Skeleton.DigitContact(distal: Self.thumb+1, pad: thumbPad, goal: thumbGoal,
                bendDirection: [-1,0,0], maximumAngles: [0.6,1.0]) else { throw RenderError.resources }
            targets.append((thumb, weight))
        }
        guard let result = rig.blendingDigits(pose, palm: RigMotion.Bone.rightHand.rawValue,
                                               contacts: targets, toleranceMetres: 0.001)
        else { throw RenderError.badCommand("Digit contact failed") }
        return result
    }
}

/// Compare the Metal skin output against the rendered bar, including the
/// sign convention of the box shader, independently of the hand solver.
struct RigGripCheck: Encodable {
    struct Opposition: Encodable {
        var rejectedUncoupledPose = false
        var padError: Float = 0
        var releaseClearance: Float = 0
        var contacts = 0
        var closePixels = 0
    }
    let size: String
    var opposition: Opposition?
    var cup: RigCupCheck?
    var heldSamples = 0
    var maximumPadError: Float = 0
    var maximumPalmError: Float = 0
    var maximumPenetration: Float = 0
    var turnRadians: Float = 0
    var maximumTipStretch: Float = 0
    var solveP99MS: Double = 0
    var maximumWristAngle: Float = 0
    var closingLead: Float = 0, openingLead: Float = 0
    var relaxedSpread: Float = 0
    var pointingLead: Float = 0
    var closePixels = 0, gameplayPixels = 0
    var released = false

    var passed: Bool {
        if let thumb = opposition {
            guard thumb.rejectedUncoupledPose, thumb.contacts == heldSamples, thumb.padError <= 0.001,
                  thumb.releaseClearance >= 0.015, thumb.closePixels >= 50 else { return false }
        }
        return pointingLead >= 0.5 && closingLead >= 0.2 && openingLead >= 0.2 && relaxedSpread >= 0.008 &&
        heldSamples >= 22 && maximumPadError <= 0.001 && maximumPalmError <= 0.001 &&
        maximumPenetration <= 0.001 && maximumTipStretch <= 0.0001 &&
        maximumWristAngle <= 0.6 && closePixels >= 500 && gameplayPixels >= 3 && solveP99MS > 0 && solveP99MS <= 0.25 && (cup?.passed ?? (turnRadians >= 0.349)) && released
    }

    mutating func measure(_ output: SkinDeformationPass.Output, binding: SkinBinding,
                          motion: RigMotion, scene: BoxSceneSnapshot) throws {
        guard let grip = motion.grip,
              let bar = scene.boxes.first(where: {
                  motion.cup == nil ? $0.size == SIMD3<Float>(0.03,0.29,0.03) : $0.actorID == RigCup.handle
              })
        else { throw RenderError.badCommand("Missing grip bar") }
        let vertices = output.vertices.contents().assumingMemoryBound(to: SkinDeformationPass.Vertex.self)
        let inverse = simd_quatf(angle: bar.headingRadians, axis: RigGrip.axis)
        let wrist = simd_quatf(vector: motion.pose.locals[RigMotion.Bone.rightHand.rawValue].rotationXYZW)
        maximumWristAngle = max(maximumWristAngle, 2*atan2(simd_length(wrist.imag), abs(wrist.real)))
        let holding = (382...403).contains(motion.sampleTime)
        var pads = [Int: SIMD3<Float>]()
        var tips = [Int: SIMD3<Float>]()
        var thumbTip: SIMD3<Float>?
        var palm = false
        for i in binding.influences.indices {
            let row = binding.influences[i]
            let index = Int(row.jointIndices.x)
            let digit = index >= RigGrip.start
            guard digit || index == RigMotion.Bone.rightHand.rawValue else { continue }
            let p = vertices[i].point
            let local = inverse.act(SIMD3(p.x,p.y,p.z) - bar.center)
            let depth = simd_reduce_min(bar.size * 0.5 - simd_abs(local))
            guard depth.isFinite else { throw RenderError.resources }
            maximumPenetration = max(maximumPenetration, depth)
            if motion.cup != nil {
                // A conservative cylinder bounds both detail levels including
                // the lip. The two handle connectors sit above and below the grip.
                let radial = simd_length(SIMD2(local.x - RigCup.offset.x,local.z))
                let wall = min(0.046-radial, min(local.y+0.080,0.075-local.y))
                let link = simd_reduce_min(SIMD3<Float>(0.0525,0.007,0.013) -
                    simd_abs(SIMD3(local.x-0.052,abs(local.y)-0.059,local.z)))
                maximumPenetration = max(maximumPenetration, wall, link)
            }
            // u=3/4,v=0 on each closed ring is the authored pad vertex.
            let vertex = binding.mesh.vertices[i]
            let pad = vertex.uv == SIMD2<Float>(0.75,0)
            if index >= RigGrip.thumb {
                guard grip.opposed, index == RigGrip.thumb + 1 else { throw RenderError.resources }
                if vertex.normal == SIMD3<Float>(0,-1,0) {
                    guard thumbTip == nil else { throw RenderError.badCommand("Duplicate thumb pad") }
                    thumbTip = local
                }
            } else if digit {
                let n = (index - RigGrip.start)/2
                guard (0..<4).contains(n) else { throw RenderError.resources }
                if vertex.normal == SIMD3<Float>(0,-1,0) { tips[n] = local }
                if pad {
                    guard pads.updateValue(local, forKey: n) == nil else { throw RenderError.resources }
                    if holding {
                        let target = SIMD3<Float>(bar.size.x/2, grip.base(n).z-0.018, grip.lower(n)+0.008-0.035)
                        maximumPadError = max(maximumPadError, simd_distance(local, target))
                    }
                }
            } else if pad && holding {
                palm = true
                maximumPalmError = max(maximumPalmError, simd_distance(local, [0,0,-bar.size.z/2]))
            }
        }
        if grip.opposed {
            guard let tip = thumbTip, var thumb = opposition else { throw RenderError.badCommand("Missing thumb pad") }
            if holding {
                let target = SIMD3<Float>(-bar.size.x/2, 0.051*grip.scale-0.018, 0.001)
                thumb.padError = max(thumb.padError,simd_distance(tip,target))
                thumb.contacts += 1
            }
            if motion.sampleTime == 415 { thumb.releaseClearance = -tip.x - bar.size.x/2 }
            opposition = thumb
        }
        for n in 0..<4 {
            guard let a = pads[n], let b = tips[n] else { throw RenderError.badCommand("Missing grip pads") }
            let distance = simd_length(SIMD2<Float>(grip.radius,0.006))
            maximumTipStretch = max(maximumTipStretch, abs(simd_distance(a,b)-distance))
        }
        if holding {
            guard palm else { throw RenderError.resources }
            heldSamples += 1
            turnRadians = max(turnRadians, abs(bar.headingRadians))
        }
        if motion.sampleTime == 336 {
            let curls = (0..<4).map { i in
                simd_quatf(vector: motion.pose.locals[RigGrip.start+2*i+1].rotationXYZW).angle
            }
            pointingLead = min(curls[0], curls[1], curls[2]) - curls[3]
        }
        if motion.sampleTime == 376 || motion.sampleTime == 409 {
            let angles = (0..<4).map { i in
                simd_quatf(vector: motion.pose.locals[RigGrip.start+2*i+1].rotationXYZW).angle
            }
            guard angles[0] > angles[1], angles[1] > angles[2], angles[2] > angles[3] else {
                throw RenderError.badCommand("Digit sequence lost")
            }
            let lead = angles[0] - angles[3]
            if motion.sampleTime == 376 { closingLead = lead } else { openingLead = lead }
        }
        if motion.sampleTime == 430, let little = tips[0], let index = tips[3],
           let global = motion.rig.globalMatrices(for: motion.pose) {
            let axis = global[RigMotion.Bone.rightHand.rawValue].columns.2
            let across = inverse.act(SIMD3(axis.x,axis.y,axis.z))
            relaxedSpread = simd_dot(index-little,across) - (grip.base(3).z-grip.base(0).z)
        }
        if motion.sampleTime == 415 {
            released = motion.pose.locals.dropFirst(RigGrip.start).elementsEqual(
                motion.rig.restPose.locals.dropFirst(RigGrip.start))
        }
    }
}
