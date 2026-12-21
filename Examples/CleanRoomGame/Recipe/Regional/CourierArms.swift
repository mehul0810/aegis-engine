import AegisCore
import CryptoKit
import Foundation
import simd

extension RegionalDrive {
    enum Bone: Int, CaseIterable {
        case root, chest, head
        case leftHip, leftKnee, leftAnkle, rightHip, rightKnee, rightAnkle
        case leftShoulder, leftElbow, leftWrist, rightShoulder, rightElbow, rightWrist

        static let arms: [(shoulder: Bone, elbow: Bone, wrist: Bone)] = [
            (.leftShoulder, .leftElbow, .leftWrist), (.rightShoulder, .rightElbow, .rightWrist)
        ]

        static func skeleton() throws -> Skeleton {
            var joints = [Skeleton.Joint]()
            func add(_ bone: Bone, _ parent: Bone?, _ offset: SIMD3<Float>) throws {
                guard joints.count == bone.rawValue, let rest = Skeleton.Transform(translation: offset)
                else { throw Failure.resources }
                joints.append(.init(id: UInt32(bone.rawValue + 1), parentIndex: parent?.rawValue, restLocal: rest))
            }
            try add(.root, nil, [0,laneHeight,0])
            try add(.chest, .root, [0,1.1,0])
            try add(.head, .chest, [0,0.43,0])
            for left in [true, false] {
                let hip: Bone = left ? .leftHip : .rightHip
                let knee: Bone = left ? .leftKnee : .rightKnee
                try add(hip, .root, [left ? -0.11 : 0.11,0.97,0])
                try add(knee, hip, [0,-0.48,0])
                try add(left ? .leftAnkle : .rightAnkle, knee, [0,-0.414,0])
            }
            for arm in arms {
                let side: Float = arm.shoulder == .leftShoulder ? -1 : 1
                try add(arm.shoulder, .chest, [side*0.23,0.34,0])
                try add(arm.elbow, arm.shoulder, [side*0.02,-0.29,0])
                try add(arm.wrist, arm.elbow, [side*0.005,-0.24,-0.04])
            }
            guard let rig = Skeleton(id: 9002, joints: joints, maximumJoints: allCases.count)
            else { throw Failure.resources }
            return rig
        }

        /// One original cycle in local space. The forward arm bends at the
        /// elbow. Shoulders lead the wrists and the head resists chest yaw.
        static func cycle(_ rig: Skeleton) throws -> SkeletalClip {
            var tracks = [SkeletalClip.Track]()
            func track(_ bone: Bone, _ angles: [Float], yaw: Bool = false) throws {
                let index = bone.rawValue
                let axis: SIMD3<Float> = yaw ? [0,1,0] : [1,0,0]
                let keys = try angles.enumerated().map { i, angle in
                    let spread: Float = bone == .leftShoulder ? -0.20 : (bone == .rightShoulder ? 0.20 : 0)
                    let rotation = simd_quatf(angle: spread, axis: [0,0,1]) * simd_quatf(angle: angle, axis: axis)
                    guard let local = Skeleton.Transform(translation: rig.joints[index].restLocal.translation,
                                                          rotationXYZW: rotation.vector) else { throw Failure.resources }
                    return SkeletalClip.Keyframe(timeSeconds: Double(i)/8, transform: local)
                }
                tracks.append(.init(jointIndex: index, keyframes: keys))
            }
            try track(.chest, [0.13,0.08,-0.02,-0.11,-0.13,-0.08,0.02,0.11,0.13], yaw: true)
            try track(.head, [-0.10,-0.06,0.02,0.08,0.10,0.06,-0.02,-0.08,-0.10], yaw: true)
            for arm in arms {
                let offset = arm.shoulder == .leftShoulder ? 4 : 0
                func shifted(_ values: [Float]) -> [Float] { (0...8).map { values[($0+offset)%8] } }
                try track(arm.shoulder, shifted([0.34,0.18,-0.13,-0.44,-0.53,-0.36,-0.02,0.26]))
                try track(arm.elbow, shifted([0.60,0.64,0.48,0.30,0.18,0.20,0.28,0.44]))
                try track(arm.wrist, shifted([-0.10,-0.14,-0.10,-0.04,0.02,0.06,0.04,-0.04]))
            }
            guard let clip = SkeletalClip(skeleton: rig, durationSeconds: 1, tracks: tracks, maximumKeyframes: 72)
            else { throw Failure.resources }
            return clip
        }
    }
}

extension RegionalDrive {
    struct ArmCheck: Encodable, Equatable {
        let minimumWristTravelMeters: Float
        let minimumElbowRangeRadians: Float
        let maximumWristStepMeters: Float
        let sleeveMarginMeters: Float
        let minimumArmPixels: Int
        let cycleSHA256: String
    }

    /// Freeze the placement at tick 24. Only pose and cast shadows change.
    /// Inspect one side at a time against the identical pose with that arm at rest.
    static func inspectArms(_ poses: [Skeleton.Pose], frames: Frames, unshadowed: Frames, scene: SceneSnapshot,
                            capture: Bool) throws -> (ArmCheck, Data?) {
        guard poses.count == 24 else { throw Failure.route }
        let rig = frames.skin.binding.skeleton
        var globals = [[simd_float4x4]]()
        var pixelsChanged = Int.max
        var margin = Float.infinity
        let binding = frames.skin.binding
        let sleeves = binding.influences.indices.filter { i in
            let joint = Int(binding.influences[i].jointIndices.x)
            return Bone.arms.contains { joint == $0.elbow.rawValue || joint == $0.wrist.rawValue }
        }
        guard !sleeves.isEmpty else { throw Failure.resources }
        var stream: Data? = capture ? Data() : nil
        var digest = SHA256()
        var hashes = Set<Data>()
        for (index, pose) in poses.enumerated() {
            guard let matrices = rig.globalMatrices(for: pose) else { throw Failure.render }
            globals.append(matrices)
            // For this two-weight shell the chest-local jacket spans ±0.24 m.
            guard let palette = binding.palette(for: pose) else { throw Failure.render }
            let toChest = matrices[Bone.chest.rawValue].inverse
            for i in sleeves {
                let row = binding.influences[i]
                let p = SIMD4(binding.mesh.vertices[i].position, 1)
                let a = palette[Int(row.jointIndices.x)] * p
                let b = palette[Int(row.jointIndices.y)] * p
                let point = toChest * (a * row.weights.x + b * row.weights.y)
                margin = min(margin, abs(point.x) - 0.24)
            }
            let pixels = try frames.draw(scene, pose: pose)
            digest.update(data: pixels)
            hashes.insert(Data(SHA256.hash(data: pixels)))
            stream?.append(pixels)
            guard index == 11 || index == 23 else { continue }
            let lit = try unshadowed.draw(scene, pose: pose)
            for arm in Bone.arms {
                var locals = pose.locals
                for bone in [arm.shoulder, arm.elbow, arm.wrist] {
                    locals[bone.rawValue] = rig.joints[bone.rawValue].restLocal
                }
                guard let frozen = rig.pose(localTransforms: locals) else { throw Failure.render }
                let control = try unshadowed.draw(scene, pose: frozen)
                pixelsChanged = min(pixelsChanged, changedPixels(lit, control))
            }
        }
        var travel = Float.infinity, flexion = Float.infinity
        var largestStep: Float = 0
        for arm in Bone.arms {
            var low = Float.infinity, high = -Float.infinity
            var leastBend = Float.infinity, mostBend = -Float.infinity
            func position(_ frame: Int, _ bone: Bone) -> SIMD3<Float> {
                let p = globals[frame][bone.rawValue].columns.3
                return [p.x,p.y,p.z]
            }
            for i in globals.indices {
                let hand = position(i, arm.wrist)
                let elbow = position(i, arm.elbow)
                let upper = simd_normalize(elbow - position(i, arm.shoulder))
                let lower = simd_normalize(hand - elbow)
                let bend = acos(max(-1, min(1, simd_dot(upper, lower))))
                let delta = simd_distance(hand, position((i+1)%24, arm.wrist))
                low = min(low, hand.z)
                high = max(high, hand.z)
                leastBend = min(leastBend, bend)
                mostBend = max(mostBend, bend)
                largestStep = max(largestStep, delta)
            }
            travel = min(travel, high-low)
            flexion = min(flexion, mostBend-leastBend)
            // The left foot leads at tick 24, the right at tick 36.
            let swing = position(11, arm.wrist).z - position(23, arm.wrist).z
            guard (arm.wrist == .leftWrist ? swing : -swing) > 0.30 else { throw Failure.render }
        }
        guard margin >= 0.001, travel >= 0.35, flexion >= 0.25, largestStep <= 0.15, pixelsChanged >= 40,
              hashes.count == poses.count else { throw Failure.render }
        let check = ArmCheck(minimumWristTravelMeters: travel, minimumElbowRangeRadians: flexion,
                             maximumWristStepMeters: largestStep, sleeveMarginMeters: margin, minimumArmPixels: pixelsChanged,
                             cycleSHA256: digest.finalize().map { String(format: "%02x", $0) }.joined())
        return (check, stream)
    }

    static func changedPixels(_ pixels: Data, _ control: Data) -> Int {
        var changed = 0
        for i in stride(from: 0, to: pixels.count, by: 4) {
            if (0..<3).contains(where: { abs(Int(pixels[i+$0]) - Int(control[i+$0])) >= 8 }) {
                changed += 1
            }
        }
        return changed
    }
}
