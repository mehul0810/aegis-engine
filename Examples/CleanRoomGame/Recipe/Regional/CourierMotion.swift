import Foundation
import AegisCore
import simd

extension RegionalDrive {
    // The street mesh centres its 70 mm roadway slab at y = 0.
    static let laneHeight: Float = 0.035

    /// A flat-lane diagnostic. The simulation owns translation and orientation.
    final class CourierMotion {
        private typealias V = SIMD3<Float>
        private let rig: Skeleton
        private var previous: SIMD2<Float>?
        private var phase: Float = 0
        private var weight: Float = 0
        private(set) var pose: Skeleton.Pose
        private(set) var failed = false

        static func rig() throws -> Skeleton {
            var joints = [Skeleton.Joint]()
            func add(_ parent: Int?, _ offset: V) throws {
                guard let rest = Skeleton.Transform(translation: offset) else { throw Failure.resources }
                joints.append(.init(id: UInt32(joints.count + 1), parentIndex: parent, restLocal: rest))
            }
            try add(nil, [0,laneHeight,0])
            for s: Float in [-1,1] {
                try add(0, [s*0.11,0.97,0])
                try add(joints.count-1, [0,-0.48,0])
                try add(joints.count-1, [0,-0.414,0])
                try add(0, [s*0.23,1.44,0])
            }
            guard let skeleton = Skeleton(id: 9001, joints: joints, maximumJoints: 9) else { throw Failure.resources }
            return skeleton
        }

        init(_ rig: Skeleton, start: SIMD2<Float>) {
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
            var locals = rig.restPose.locals
            // Lower the pelvis at double support to keep both ankle targets reachable.
            guard let root = Skeleton.Transform(translation: [-0.022*sin(angle), laneHeight-0.046-0.034*cos(2*angle), 0])
            else { return nil }
            locals[0] = root
            for arm in [4,8] {
                let rotation = simd_quatf(angle: (arm == 4 ? -0.44 : 0.44)*cos(angle), axis: [1,0,0])
                guard let shoulder = Skeleton.Transform(translation: locals[arm].translation,
                                                        rotationXYZW: rotation.vector) else { return nil }
                locals[arm] = shoulder
            }
            guard var fitted = rig.pose(localTransforms: locals) else { return nil }
            for ankle in [3,7] {
                let t = (phase + (ankle == 3 ? 0 : 0.5)).truncatingRemainder(dividingBy: 1)
                let swing = max(0, 2*t - 1)
                let z: Float = t <= 0.5 ? (t - 0.25)*1.32 : 0.33*cos(.pi*swing)
                let lift: Float = 0.095*sin(.pi*swing)
                let target = V(ankle == 3 ? -0.11 : 0.11, laneHeight + 0.076 + lift, z)
                guard let solved = rig.fitting(fitted, tip: ankle, to: target, bendDirection: [0,0,-1],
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
    }

    /// Compare independent foot anchors on the unsteered 60 Hz approach.
    /// At 3.3 m/s a 1.32 m cycle lasts 24 ticks.
    static func checkStride(_ walk: [SceneSnapshot], frames: Frames, start: SIMD2<Float>,
                            capture: String?) throws -> (StrideCheck, Data?) {
        guard walk.count == 45 else { throw Failure.route }
        let binding = frames.skin.binding
        let rig = binding.skeleton
        // Measure the actual shoe geometry after skinning, independent of IK targets.
        func shoe(_ joint: UInt16) throws -> [SIMD4<Float>] {
            var points = [SIMD4<Float>]()
            for (vertex, row) in zip(binding.mesh.vertices, binding.influences) where row.jointIndices.x == joint {
                guard row.weights.x == 1 else { throw Failure.resources }
                points.append(SIMD4(vertex.position, 1))
            }
            guard let bottom = points.map(\.y).min(), abs(bottom - laneHeight) <= 0.002 else { throw Failure.render }
            return points
        }
        let left = try shoe(3), right = try shoe(7)
        let motion = CourierMotion(rig, start: start)
        var drift: Float = 0
        var clearance = Float.infinity
        var anchor = SIMD3<Float>.zero
        var first: Skeleton.Pose?
        var selected: Data?
        var changed = 0
        for (index, scene) in walk.enumerated() {
            motion.step(scene)
            guard !motion.failed else { throw Failure.render }
            let tick = index + 1
            if tick < 13 { continue }
            guard let matrices = binding.palette(for: motion.pose) else { throw Failure.render }
            func foot(_ joint: Int) -> SIMD3<Float> {
                let points = joint == 3 ? left : right
                var sole = matrices[joint] * points[0]
                for point in points.dropFirst() {
                    let candidate = matrices[joint] * point
                    if candidate.y < sole.y { sole = candidate }
                }
                return [scene.player.position.x + sole.x, sole.y - laneHeight, scene.player.position.y + sole.z]
            }
            let planted = (tick-1) / 12 % 2 == 0 ? 3 : 7
            let contact = foot(planted)
            if tick % 12 == 1 { anchor = contact }
            drift = max(drift, simd_distance(contact, anchor), abs(contact.y))
            if tick % 12 == 6 {
                clearance = min(clearance, foot(10-planted).y)
            }
            if tick == 18 { first = motion.pose }
            if tick == 18 || tick == 30 {
                let pixels = try frames.draw(scene, pose: motion.pose)
                if capture == (tick == 18 ? "stride-left" : "stride-right") { selected = pixels }
                if tick == 30, let first {
                    let control = try frames.draw(scene, pose: first)
                    for i in stride(from: 0, to: pixels.count, by: 4) {
                        if (0..<3).contains(where: { abs(Int(pixels[i+$0]) - Int(control[i+$0])) >= 8 }) {
                            changed += 1
                        }
                    }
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
        return (StrideCheck(plantedDriftMeters: drift, swingClearanceMeters: clearance,
                            oppositePosePixels: changed), selected)
    }
}
