import Foundation
import AegisCore
import simd

extension RegionalDrive {
    // The street mesh centres its 70 mm roadway slab at y = 0.
    static let laneHeight: Float = 0.035

    /// A flat-lane diagnostic. The simulation owns translation and orientation.
    final class CourierMotion {
        struct Gait: Sendable {
            let phase: Float
            let eighths: UInt8

            init?(phase: Float, eighths: UInt8) {
                guard phase.isFinite, phase.bitPattern & 0x80000000 == 0, phase < 1, (1...8).contains(eighths)
                else { return nil }
                self.phase = phase
                self.eighths = eighths
            }
        }
        private typealias V = SIMD3<Float>
        private let rig: Skeleton
        private var previous: SIMD2<Float>?
        private var phase: Float = 0
        private var weight: Float = 0
        private(set) var pose: Skeleton.Pose
        private(set) var failed = false

        private let cycle: SkeletalClip

        init(_ rig: Skeleton, start: SIMD2<Float>) throws {
            cycle = try Bone.cycle(rig)
            self.rig = rig
            previous = start
            pose = rig.restPose
        }

        func reset(_ start: SIMD2<Float>?) {
            previous = start
            phase = 0
            weight = 0
            pose = rig.restPose
            failed = false
        }

        func checkpoint(_ scene: SceneSnapshot) -> Gait? {
            let steps = weight * 8
            guard rig.id == 9003, !failed, !scene.driving, previous == scene.player.position,
                  steps.isFinite, steps >= 1, steps <= 8, steps.rounded(.towardZero) == steps else { return nil }
            return Gait(phase: phase, eighths: UInt8(steps))
        }

        /// Restore without stepping from the route's initial position or decaying the blend.
        func restore(_ gait: Gait, scene: SceneSnapshot) -> Bool {
            guard rig.id == 9003, !scene.driving else { return false }
            let oldPhase = phase, oldWeight = weight, oldPrevious = previous, oldPose = pose, oldFailed = failed
            phase = gait.phase
            weight = Float(gait.eighths) / 8
            previous = scene.player.position
            guard let stride = stridePose(), let restored = rig.blendedPose(from: rig.restPose, to: stride, weight: weight)
            else {
                phase = oldPhase; weight = oldWeight; previous = oldPrevious; pose = oldPose; failed = oldFailed
                return false
            }
            pose = restored
            failed = false
            return true
        }

        func step(_ scene: SceneSnapshot) {
            if scene.driving {
                if previous != nil { reset(nil) }
                return
            }
            let position = scene.player.position
            defer { previous = position }
            guard let previous else { return }
            let distance = simd_dot(position - previous, scene.player.forward)
            phase += distance / 1.32
            phase -= floor(phase)
            weight = min(1, max(0, weight + (abs(distance) > 0.0001 ? 0.125 : -0.125)))
            guard weight > 0 else { pose = rig.restPose; return }
            guard let stride = stridePose(), let next = rig.blendedPose(from: rig.restPose, to: stride, weight: weight)
            else { failed = true; pose = rig.restPose; return }
            pose = next
        }

        private func stridePose() -> Skeleton.Pose? {
            let angle = phase * 2 * Float.pi
            guard var locals = cycle.sample(at: Double(phase), wrap: .loop)?.locals else { return nil }
            // Lower the pelvis at double support to keep both ankle targets reachable.
            guard let root = Skeleton.Transform(translation: [-0.022*sin(angle), laneHeight-0.046-0.034*cos(2*angle), 0])
            else { return nil }
            locals[0] = root
            guard var fitted = rig.pose(localTransforms: locals) else { return nil }
            for ankle in [Bone.leftAnkle, .rightAnkle] {
                let t = (phase + (ankle == .leftAnkle ? 0 : 0.5)).truncatingRemainder(dividingBy: 1)
                let swing = max(0, 2*t - 1)
                let z: Float = t <= 0.5 ? (t - 0.25)*1.32 : 0.33*cos(.pi*swing)
                let lift: Float = 0.095*sin(.pi*swing)
                let target = V(ankle == .leftAnkle ? -0.11 : 0.11, laneHeight + 0.076 + lift, z)
                guard let solved = rig.fitting(fitted, tip: ankle.rawValue, to: target, bendDirection: [0,0,-1],
                                               tipOrientation: [0,0,0,1]) else { return nil }
                fitted = solved
            }
            return fitted
        }
    }
}

extension RegionalDrive {
    struct StrideCheck: Encodable {
        let plantedDriftMeters: Float
        let swingClearanceMeters: Float
        let oppositePosePixels: Int
        let arms: ArmCheck
    }

    /// Compare independent foot anchors on the unsteered 60 Hz approach.
    /// At 3.3 m/s a 1.32 m cycle lasts 24 ticks.
    static func checkStride(_ walk: [SceneSnapshot], frames: Frames, unshadowed: Frames, start: SIMD2<Float>,
                            capture: String?, cycle: CycleView?) throws -> (StrideCheck, Data?) {
        guard walk.count == 45 else { throw Failure.route }
        let binding = frames.skin.binding
        let rig = binding.skeleton
        // Measure the actual shoe geometry after skinning, independent of IK targets.
        func shoe(_ joint: Bone) throws -> [SIMD4<Float>] {
            var points = [SIMD4<Float>]()
            for (vertex, row) in zip(binding.mesh.vertices, binding.influences) where row.jointIndices.x == joint.rawValue {
                guard row.weights.x == 1 else { throw Failure.resources }
                points.append(SIMD4(vertex.position, 1))
            }
            guard let bottom = points.map(\.y).min(), abs(bottom - laneHeight) <= 0.002 else { throw Failure.render }
            return points
        }
        let left = try shoe(.leftAnkle), right = try shoe(.rightAnkle)
        let motion = try CourierMotion(rig, start: start)
        var drift: Float = 0
        var clearance = Float.infinity
        var anchors = [SIMD3<Float>]()
        var first: Skeleton.Pose?
        var selected: Data?
        var changed = 0
        var poses = [Skeleton.Pose]()
        for (index, scene) in walk.enumerated() {
            motion.step(scene)
            guard !motion.failed else { throw Failure.render }
            let tick = index + 1
            if tick < 13 { continue }
            if tick <= 36 { poses.append(motion.pose) }
            guard let matrices = binding.palette(for: motion.pose) else { throw Failure.render }
            func foot(_ joint: Bone, soleOnly: Bool) -> [SIMD3<Float>] {
                let points = joint == .leftAnkle ? left : right
                let offset = SIMD3(scene.player.position.x, -laneHeight, scene.player.position.y)
                return points.compactMap { point in
                    if soleOnly && abs(point.y - laneHeight) > 0.00001 { return nil }
                    let p = matrices[joint.rawValue] * point
                    return SIMD3(p.x,p.y,p.z) + offset
                }
            }
            let planted: Bone = (tick-1) / 12 % 2 == 0 ? .leftAnkle : .rightAnkle
            // Track corresponding vertices. A flat outsole has no unique lowest point.
            let contact = foot(planted, soleOnly: true)
            if tick % 12 == 1 { anchors = contact }
            guard !contact.isEmpty, anchors.count == contact.count else { throw Failure.render }
            for (p, anchor) in zip(contact, anchors) {
                drift = max(drift, simd_distance(p, anchor), abs(p.y))
            }
            if tick % 12 == 6 {
                let lifted = foot(planted == .leftAnkle ? .rightAnkle : .leftAnkle, soleOnly: false)
                guard let bottom = lifted.map(\.y).min() else { throw Failure.render }
                clearance = min(clearance, bottom)
            }
            if tick == 18 { first = motion.pose }
            if tick == 18 || tick == 30 {
                let pixels = try frames.draw(scene, pose: motion.pose)
                if capture == (tick == 18 ? "stride-left" : "stride-right") { selected = pixels }
                if tick == 30, let first {
                    let control = try frames.draw(scene, pose: first)
                    changed = changedPixels(pixels, control)
                }
            }
        }
        guard drift <= 0.002, clearance.isFinite, clearance >= 0.06, changed >= 100 else { throw Failure.render }
        // Eight stationary ticks must settle, including after a reversal.
        guard let stopped = walk.last else { throw Failure.route }
        for _ in 0..<8 { motion.step(stopped) }
        guard motion.pose.locals == rig.restPose.locals else { throw Failure.render }
        for snapshot in walk.suffix(12).reversed() { motion.step(snapshot) }
        guard !motion.failed, motion.pose.locals != rig.restPose.locals else { throw Failure.render }
        for _ in 0..<8 { motion.step(walk[33]) }
        guard motion.pose.locals == rig.restPose.locals else { throw Failure.render }
        var boarded = stopped
        boarded.driving = true
        motion.step(boarded)
        motion.step(stopped)
        guard motion.pose.locals == rig.restPose.locals else { throw Failure.render }
        motion.reset(start)
        for snapshot in walk.prefix(18) { motion.step(snapshot) }
        guard !motion.failed, motion.pose.locals == first?.locals else { throw Failure.render }
        let (arms, stream) = try inspectArms(poses, frames: frames, unshadowed: unshadowed,
                                             scene: walk[23], capture: cycle)
        return (StrideCheck(plantedDriftMeters: drift, swingClearanceMeters: clearance,
                            oppositePosePixels: changed, arms: arms), stream ?? selected)
    }
}
