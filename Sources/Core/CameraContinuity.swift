import simd

/// A world-axis-aligned player visibility proxy relative to the supplied anchor.
/// Each bound must be finite, ordered, and within −16...16 metres.
public struct CameraVisibilityProxy: Sendable {
    public let lower: SIMD3<Float>
    public let upper: SIMD3<Float>

    public init?(lower: SIMD3<Float>, upper: SIMD3<Float>) {
        for axis in 0..<3 {
            guard (-16...16).contains(lower[axis]), (-16...16).contains(upper[axis]),
                  lower[axis] < upper[axis] else { return nil }
        }
        self.lower = lower
        self.upper = upper
    }
}

/// Opt-in, fixed-budget camera placement prototype. No renderer state is modified.
/// Visibility tests sample the proxy; they do not prove the complete silhouette is visible.
public struct CameraContinuity: Sendable {
    public enum Outcome: Equatable, Sendable {
        /// The eye is collision-free and the bounded proxy samples passed the visibility tests.
        case tracking(eye: SIMD3<Float>)
        /// The last collision-free eye is held; only sampled proxy visibility is reported.
        case blocked(heldEye: SIMD3<Float>, proxySamplesVisible: Bool)
        /// No accepted initial eye was found or supplied; the bounded search is not exhaustive.
        case noInitialView
        /// Inputs are invalid or the retained eye is no longer collision-free.
        case invalidInput
    }

    public static let maximumWalls = 128
    private let proxy: CameraVisibilityProxy
    private let walls: [Bounds]
    private let occluders: CameraOccluders
    private let anticipation: Float
    private let speed: Float
    private var previous: SIMD3<Float>?
    private var seedRejected = false
    private let clearance: Float = 0.15

    /// Accepts at most 128 validated walls and 64 occluders. `anticipation` is a horizontal
    /// radius in 0...32 metres; `speed` is a maximum eye speed in 0.1...20 metres per second.
    public init?(proxy: CameraVisibilityProxy, walls: [Bounds], occluders: CameraOccluders,
                 anticipation: Float, speed: Float) {
        guard walls.count <= Self.maximumWalls, (0...32).contains(anticipation),
              (0.1...20).contains(speed), walls.allSatisfy({ wall in
                  (-1024...1024).contains(wall.lower.x) && (-1024...1024).contains(wall.lower.y)
                      && (-1024...1024).contains(wall.upper.x) && (-1024...1024).contains(wall.upper.y)
              }) else { return nil }
        self.proxy = proxy
        self.walls = walls
        self.occluders = occluders
        self.anticipation = anticipation
        self.speed = speed
    }

    /// Forget the previous eye at route resets or mode changes.
    public mutating func reset() { previous = nil; seedRejected = false }

    /// Validate and retain an existing eye before opting in during a session. Call `reset` first.
    /// A rejected seed leaves the solver uninitialized; no unsafe eye is returned.
    public mutating func seed(eye: SIMD3<Float>, anchor: SIMD3<Float>, target: SIMD3<Float>, aspect: Float) -> Outcome {
        guard previous == nil, !seedRejected, inputsValid(anchor: anchor, target: target, eye: eye, aspect: aspect) else {
            return .invalidInput
        }
        guard visible(eye: eye, anchor: anchor, target: target, aspect: aspect) else {
            seedRejected = true
            return .noInitialView
        }
        previous = eye
        return .tracking(eye: eye)
    }

    /// Uses a 60-degree vertical FOV and 0.08...140 m depth range, matching the current lab.
    /// Elapsed time is clamped to 1/30 s; the camera moves at most `speed * clampedElapsed`.
    /// The caller controls the aim point, so changes in camera orientation are not bounded here.
    public mutating func update(anchor: SIMD3<Float>, target: SIMD3<Float>, preferredEye: SIMD3<Float>,
                                aspect: Float, elapsed: Float) -> Outcome {
        guard inputsValid(anchor: anchor, target: target, eye: preferredEye, aspect: aspect),
              elapsed.isFinite, elapsed >= 0 else { return .invalidInput }
        guard !seedRejected else { return .noInitialView }
        let limit = speed * min(elapsed, 1.0 / 30.0)
        let planDirection = SIMD2<Float>(target.x - anchor.x, target.z - anchor.z)
        let length = simd_length(planDirection)
        guard length.isFinite, length > 0.001 else { return .invalidInput }
        let right = SIMD2<Float>(-planDirection.y, planDirection.x) / length
        let lowerHeight = anchor.y + proxy.lower.y + (proxy.upper.y - proxy.lower.y) * 0.83
        let near = occluders.volumes.contains { volume in
            let dx = max(0, max(volume.lower.x - anchor.x, anchor.x - volume.upper.x))
            let dz = max(0, max(volume.lower.z - anchor.z, anchor.z - volume.upper.z))
            return dx * dx + dz * dz <= anticipation * anticipation
        }
        if let previous, !cameraClear(previous) { return .invalidInput }

        // Seven direct candidates plus two bounded waypoints around a blocked direct path.
        for index in 0..<9 {
            let candidate: SIMD3<Float>
            switch index {
            case 0: candidate = near ? SIMD3(preferredEye.x, lowerHeight, preferredEye.z) : preferredEye
            case 1: candidate = near ? preferredEye : SIMD3(preferredEye.x, lowerHeight, preferredEye.z)
            case 2: candidate = SIMD3(preferredEye.x + right.x * 0.5, lowerHeight, preferredEye.z + right.y * 0.5)
            case 3: candidate = SIMD3(preferredEye.x - right.x * 0.5, lowerHeight, preferredEye.z - right.y * 0.5)
            case 4: candidate = SIMD3(preferredEye.x, anchor.y + proxy.upper.y + 2.2, preferredEye.z)
            case 5:
                guard let previous else { continue }
                let lateral = simd_dot(SIMD2<Float>(preferredEye.x - previous.x, preferredEye.z - previous.z), right)
                candidate = previous + SIMD3(right.x * lateral, 0, right.y * lateral)
            case 6:
                guard let previous else { continue }
                candidate = previous + SIMD3(planDirection.x / length * 0.5, 0, planDirection.y / length * 0.5)
            case 7: candidate = SIMD3(preferredEye.x + right.x * 3, lowerHeight, preferredEye.z + right.y * 3)
            default: candidate = SIMD3(preferredEye.x - right.x * 3, lowerHeight, preferredEye.z - right.y * 3)
            }
            guard visible(eye: candidate, anchor: anchor, target: target, aspect: aspect) else { continue }
            guard let previous else {
                self.previous = candidate
                return .tracking(eye: candidate)
            }
            let delta = candidate - previous
            let distance = simd_length(delta)
            guard distance.isFinite else { continue }
            if (index == 5 || index == 6) && distance <= 0.00001 { continue }
            let next = distance <= limit || distance == 0 ? candidate : previous + delta * (limit / distance)
            if distance > 0.00001 && next == previous { continue }
            guard sweptClear(from: previous, to: next),
                  visible(eye: next, anchor: anchor, target: target, aspect: aspect) else { continue }
            self.previous = next
            return .tracking(eye: next)
        }
        guard let previous else { return .noInitialView }
        return .blocked(heldEye: previous, proxySamplesVisible: visible(eye: previous, anchor: anchor,
                                                                        target: target, aspect: aspect))
    }

    private func inputsValid(anchor: SIMD3<Float>, target: SIMD3<Float>, eye: SIMD3<Float>, aspect: Float) -> Bool {
        let plan = SIMD2<Float>(target.x - anchor.x, target.z - anchor.z)
        let length = simd_length(plan)
        return (0..<3).allSatisfy { (-2048...2048).contains(anchor[$0]) && (-2048...2048).contains(target[$0])
            && (-2048...2048).contains(eye[$0]) } && (0.25...4).contains(aspect) && length.isFinite && length > 0.001
    }

    private func cameraClear(_ eye: SIMD3<Float>) -> Bool {
        let plan = SIMD2<Float>(eye.x, eye.z)
        return !walls.contains { $0.contains(plan, margin: clearance) } && segmentClear(eye, eye, padding: clearance)
    }

    private func sweptClear(from: SIMD3<Float>, to: SIMD3<Float>) -> Bool {
        let start = SIMD2<Float>(from.x, from.z)
        let end = SIMD2<Float>(to.x, to.z)
        let distance = simd_distance(start, end)
        return cameraClear(to) && (distance == 0 || FollowCamera.clearDistance(from: start, toward: end,
                                                                               blockers: walls) >= distance)
            && segmentClear(from, to, padding: clearance)
    }

    private func visible(eye: SIMD3<Float>, anchor: SIMD3<Float>, target: SIMD3<Float>, aspect: Float) -> Bool {
        guard cameraClear(eye) else { return false }
        let eyePlan = SIMD2<Float>(eye.x, eye.z)
        let anchorPlan = SIMD2<Float>(anchor.x, anchor.z)
        let anchorDistance = simd_distance(eyePlan, anchorPlan)
        guard anchorDistance.isFinite,
              anchorDistance == 0 || FollowCamera.clearDistance(from: eyePlan, toward: anchorPlan,
                                                                blockers: walls) >= anchorDistance else { return false }
        let direction = target - eye
        let length = simd_length(direction)
        guard length.isFinite, length > 0.001 else { return false }
        let forward = direction / length
        let sideVector = simd_cross(forward, SIMD3<Float>(0, 1, 0))
        let sideLength = simd_length(sideVector)
        guard sideLength.isFinite, sideLength > 0.001 else { return false }
        let side = sideVector / sideLength
        let up = simd_cross(side, forward)
        let tangent = tan(Float.pi / 6)
        // A bounded 3×3×3 sample is conservative at these points, not a proof of the full silhouette.
        for sample in 0..<27 {
            let fraction = SIMD3<Float>(Float(sample % 3), Float((sample / 3) % 3), Float(sample / 9)) * 0.5
            let point = anchor + proxy.lower + (proxy.upper - proxy.lower) * fraction
            let relative = point - eye
            let depth = simd_dot(forward, relative)
            guard depth.isFinite, (0.08...140).contains(depth),
                  abs(simd_dot(up, relative)) <= depth * tangent,
                  abs(simd_dot(side, relative)) <= depth * tangent * aspect,
                  segmentClear(eye, point, padding: 0) else { return false }
            let end = SIMD2<Float>(point.x, point.z)
            let distance = simd_distance(eyePlan, end)
            guard distance.isFinite, distance == 0 || FollowCamera.clearDistance(from: eyePlan, toward: end,
                                                                                 blockers: walls) >= distance else { return false }
        }
        return true
    }

    /// Conservative segment/box test, including endpoints and padded boundaries.
    private func segmentClear(_ start: SIMD3<Float>, _ end: SIMD3<Float>, padding: Float) -> Bool {
        let delta = end - start
        guard (0..<3).allSatisfy({ delta[$0].isFinite }) else { return false }
        for volume in occluders.volumes {
            var enter: Float = 0
            var leave: Float = 1
            var intersects = true
            for axis in 0..<3 {
                let lower = volume.lower[axis] - padding
                let upper = volume.upper[axis] + padding
                if delta[axis] == 0 {
                    if start[axis] < lower || start[axis] > upper { intersects = false; break }
                } else {
                    let a = (lower - start[axis]) / delta[axis]
                    let b = (upper - start[axis]) / delta[axis]
                    enter = max(enter, min(a, b))
                    leave = min(leave, max(a, b))
                    if enter > leave { intersects = false; break }
                }
            }
            if intersects { return false }
        }
        return true
    }
}
