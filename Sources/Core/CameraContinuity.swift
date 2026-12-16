import simd

/// A world-axis-aligned player visibility proxy relative to the supplied anchor.
/// Each bound must be finite, ordered, and within −16...16 metres.
public struct CameraVisibilityProxy: Sendable {
    public let lower: SIMD3<Float>
    public let upper: SIMD3<Float>

    /// A world-aligned body proxy relative to the subject anchor. Boundary
    /// touches are unsafe. This does not check the camera's full near plane.
    public func clears(eye: SIMD3<Float>, anchor: SIMD3<Float>, margin: Float = 0) -> Bool {
        guard margin.isFinite, margin >= 0 else { return false }
        let offset = eye - anchor
        var outside = false
        for axis in 0..<3 {
            guard offset[axis].isFinite else { return false }
            if offset[axis] < lower[axis] - margin || offset[axis] > upper[axis] + margin {
                outside = true
            }
        }
        return outside
    }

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

    /// Result of the opt-in framed update. A target is present only when an eye is returned.
    public struct FramedOutcome: Sendable {
        public let placement: Outcome
        public let target: SIMD3<Float>?
    }

    public struct Diagnostic: Equatable, Sendable {
        public enum Obstacle: Equatable, Sendable {
            /// Zero-based position in the supplied wall array, stable for this configuration.
            case wall(Int)
            /// Zero-based position in the supplied camera-only volume array.
            case occluder(Int)
        }

        public enum Reason: Equatable, Sendable {
            case eyeClearance(Obstacle)
            case sweptPath(Obstacle)
            case anchorLine(Obstacle)
            case proxyLine(sample: Int, obstacle: Obstacle)
            case outsideFrustum(sample: Int)
            case invalidGeometry
            case noMovement
        }

        public enum Stage: Equatable, Sendable {
            case seed, priorEye, candidate(Int), candidateStep(Int), boundedAim, retreat, heldAim
        }

        public struct Rejection: Equatable, Sendable {
            public let stage: Stage
            public let reason: Reason
            public let eye: SIMD3<Float>
            public let target: SIMD3<Float>
        }

        public struct Hold: Equatable, Sendable {
            public let eye: SIMD3<Float>
            public let target: SIMD3<Float>
            public let proxySamplesVisible: Bool
        }

        /// Storage is limited to a single solver call.
        public static let rejectionLimit = 16
        public fileprivate(set) var rejections: [Rejection] = []
        public fileprivate(set) var omittedRejections = 0
        public fileprivate(set) var hold: Hold?
    }

    private let diagnosticsEnabled: Bool
    public private(set) var lastDiagnostic: Diagnostic?

    private mutating func startDiagnostic() {
        lastDiagnostic = diagnosticsEnabled ? Diagnostic() : nil
    }

    private mutating func reject(_ stage: Diagnostic.Stage, _ reason: Diagnostic.Reason,
                                 eye: SIMD3<Float>, target: SIMD3<Float>) {
        guard let count = lastDiagnostic?.rejections.count else { return }
        if count < Diagnostic.rejectionLimit {
            lastDiagnostic?.rejections.append(.init(stage: stage, reason: reason, eye: eye, target: target))
        } else {
            lastDiagnostic?.omittedRejections += 1
        }
    }

    /// Maximum change of the rendered view direction, in radians per second.
    public static let maximumAimSpeed: Float = 2
    public static let maximumWalls = 128
    private let proxy: CameraVisibilityProxy
    private let walls: [Bounds]
    private let occluders: CameraOccluders
    private let anticipation: Float
    private let speed: Float
    private var previous: SIMD3<Float>?
    private var previousForward: SIMD3<Float>?
    private var previousAnchor: SIMD3<Float>?
    private var seedRejected = false
    private let clearance: Float = 0.15

    /// Accepts at most 128 validated walls and 64 occluders. `anticipation` is a horizontal
    /// radius in 0...32 metres; `speed` is a maximum eye speed in 0.1...20 metres per second.
    public init?(proxy: CameraVisibilityProxy, walls: [Bounds], occluders: CameraOccluders,
                 anticipation: Float, speed: Float, diagnosticsEnabled: Bool = false) {
        guard walls.count <= Self.maximumWalls, (0...32).contains(anticipation),
              (0.1...20).contains(speed), walls.allSatisfy({ wall in
                  (-1024...1024).contains(wall.lower.x) && (-1024...1024).contains(wall.lower.y)
                      && (-1024...1024).contains(wall.upper.x) && (-1024...1024).contains(wall.upper.y)
              }) else { return nil }
        self.diagnosticsEnabled = diagnosticsEnabled
        self.proxy = proxy
        self.walls = walls
        self.occluders = occluders
        self.anticipation = anticipation
        self.speed = speed
    }

    /// Forget the previous eye at route resets or mode changes.
    public mutating func reset() { previous = nil; previousForward = nil; previousAnchor = nil; seedRejected = false; lastDiagnostic = nil }

    /// Validate and retain an existing eye before opting in during a session. Call `reset` first.
    /// A rejected seed leaves the solver uninitialized; no unsafe eye is returned.
    public mutating func seed(eye: SIMD3<Float>, anchor: SIMD3<Float>, target: SIMD3<Float>, aspect: Float) -> Outcome {
        startDiagnostic()
        guard previous == nil, !seedRejected, inputsValid(anchor: anchor, target: target, eye: eye, aspect: aspect) else {
            return .invalidInput
        }
        if let reason = visibilityFailure(eye: eye, anchor: anchor, target: target, aspect: aspect) {
            reject(.seed, reason, eye: eye, target: target)
            seedRejected = true
            return .noInitialView
        }
        previous = eye
        previousForward = simd_normalize(target - eye)
        previousAnchor = anchor
        return .tracking(eye: eye)
    }

    /// Uses a 60-degree vertical FOV and 0.08...140 m depth range, matching the current lab.
    /// Elapsed time is clamped to 1/30 s; the camera moves at most `speed * clampedElapsed`.
    /// The caller controls the aim point, so changes in camera orientation are not bounded here.
    public mutating func update(anchor: SIMD3<Float>, target: SIMD3<Float>, preferredEye: SIMD3<Float>,
                                aspect: Float, elapsed: Float) -> Outcome {
        startDiagnostic()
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
        if let previous, let reason = eyeFailure(previous) {
            reject(.priorEye, reason, eye: previous, target: target)
            return .invalidInput
        }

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
            if let reason = visibilityFailure(eye: candidate, anchor: anchor, target: target, aspect: aspect) {
                reject(.candidate(index), reason, eye: candidate, target: target)
                continue
            }
            guard let previous else {
                self.previous = candidate
                return .tracking(eye: candidate)
            }
            let delta = candidate - previous
            let distance = simd_length(delta)
            guard distance.isFinite else {
                reject(.candidate(index), .invalidGeometry, eye: candidate, target: target)
                continue
            }
            if (index == 5 || index == 6) && distance <= 0.00001 {
                reject(.candidate(index), .noMovement, eye: candidate, target: target)
                continue
            }
            let next = distance <= limit || distance == 0 ? candidate : previous + delta * (limit / distance)
            if distance > 0.00001 && next == previous {
                reject(.candidateStep(index), .noMovement, eye: next, target: target)
                continue
            }
            if let reason = sweepFailure(from: previous, to: next)
                ?? visibilityFailure(eye: next, anchor: anchor, target: target, aspect: aspect) {
                reject(.candidateStep(index), reason, eye: next, target: target)
                continue
            }
            self.previous = next
            return .tracking(eye: next)
        }
        guard let previous else { return .noInitialView }
        let failure = visibilityFailure(eye: previous, anchor: anchor, target: target, aspect: aspect)
        if let failure { reject(.heldAim, failure, eye: previous, target: target) }
        lastDiagnostic?.hold = .init(eye: previous, target: target, proxySamplesVisible: failure == nil)
        return .blocked(heldEye: previous, proxySamplesVisible: failure == nil)
    }

    /// A seeded update that also bounds rendered aim rotation and validates the resulting view.
    /// Use consistently after `seed`; the older `update` API leaves aim under caller control.
    /// A blocked result may still report false if geometry or the bounded aim prevents visibility.
    public mutating func updateFramed(anchor: SIMD3<Float>, target: SIMD3<Float>, preferredEye: SIMD3<Float>,
                                      aspect: Float, elapsed: Float) -> FramedOutcome {
        startDiagnostic()
        guard let oldEye = previous, let oldForward = previousForward else {
            return FramedOutcome(placement: seedRejected ? .noInitialView : .invalidInput, target: nil)
        }
        var trial = self
        let placement = trial.update(anchor: anchor, target: target, preferredEye: preferredEye,
                                     aspect: aspect, elapsed: elapsed)
        lastDiagnostic = trial.lastDiagnostic
        lastDiagnostic?.hold = nil
        // The unframed trial's hold is provisional. The final bounded aim is tested below.
        if lastDiagnostic?.rejections.last?.stage == .heldAim { lastDiagnostic?.rejections.removeLast() }
        var stationaryTracking: (target: SIMD3<Float>, forward: SIMD3<Float>)?
        switch placement {
        case .invalidInput, .noInitialView:
            return FramedOutcome(placement: placement, target: nil)
        case let .tracking(eye):
            let framed = frame(stage: .boundedAim, eye: eye, anchor: anchor, target: target, aspect: aspect,
                               previousForward: oldForward, elapsed: elapsed)
            if framed.visible {
                if eye != oldEye {
                    previous = trial.previous
                    previousForward = framed.forward
                    previousAnchor = anchor
                    return FramedOutcome(placement: .tracking(eye: eye), target: framed.target)
                }
                stationaryTracking = (framed.target, framed.forward)
            }
        case .blocked:
            break
        }
        // When the player approaches a held eye, move it in the player's direction
        // before the full proxy no longer fits. Every proposed move remains swept-clear
        // and is independently checked with the bounded rendered aim.
        if let priorAnchor = previousAnchor,
           let nextEye = retreatingEye(eye: oldEye, anchor: anchor, priorAnchor: priorAnchor,
                                       target: target, aspect: aspect, elapsed: elapsed) {
            let moved = frame(stage: .retreat, eye: nextEye, anchor: anchor, target: target, aspect: aspect,
                              previousForward: oldForward, elapsed: elapsed)
            if moved.visible {
                previous = nextEye
                previousForward = moved.forward
                previousAnchor = anchor
                return FramedOutcome(placement: .tracking(eye: nextEye), target: moved.target)
            }
        }
        if let stationaryTracking {
            previous = trial.previous
            previousForward = stationaryTracking.forward
            previousAnchor = anchor
            return FramedOutcome(placement: .tracking(eye: oldEye), target: stationaryTracking.target)
        }
        // Do not commit a proposed eye if its bounded aim cannot frame the proxy. The
        // previous collision-free eye is retained, and visibility is tested independently.
        let held = frame(stage: .heldAim, eye: oldEye, anchor: anchor, target: target, aspect: aspect,
                         previousForward: oldForward, elapsed: elapsed)
        lastDiagnostic?.hold = .init(eye: oldEye, target: held.target, proxySamplesVisible: held.visible)
        previousForward = held.forward
        previousAnchor = anchor
        return FramedOutcome(placement: .blocked(heldEye: oldEye, proxySamplesVisible: held.visible),
                             target: held.target)
    }

    private mutating func retreatingEye(eye: SIMD3<Float>, anchor: SIMD3<Float>, priorAnchor: SIMD3<Float>,
                               target: SIMD3<Float>, aspect: Float, elapsed: Float) -> SIMD3<Float>? {
        let travel = SIMD2<Float>(anchor.x - priorAnchor.x, anchor.z - priorAnchor.z)
        let travelLength = simd_length(travel)
        let towardEye = SIMD2<Float>(eye.x - anchor.x, eye.z - anchor.z)
        guard travelLength.isFinite, travelLength > 0.00001, simd_dot(travel, towardEye) > 0 else { return nil }
        let center = anchor + (proxy.lower + proxy.upper) * 0.5
        // Enclosing-sphere fit is conservative for either the vertical or horizontal FOV.
        // The extra 1.5 m gives the bounded eye movement time to respond before the fit is lost.
        let halfAngle = min(Float.pi / 6, atan(tan(Float.pi / 6) * aspect))
        let fittingDistance = simd_length(proxy.upper - proxy.lower) * 0.5 / sin(halfAngle)
        let gap = simd_distance(eye, center)
        guard gap < fittingDistance + 1.5 else { return nil }
        let amount = speed * min(elapsed, 1 / 30)
        guard amount > 0 else { return nil }
        let direction = travel / travelLength
        let next = eye + SIMD3<Float>(direction.x * amount, 0, direction.y * amount)
        guard next != eye, simd_distance(next, center) > gap else { return nil }
        if let reason = sweepFailure(from: eye, to: next) {
            reject(.retreat, reason, eye: next, target: target)
            return nil
        }
        return next
    }

    private mutating func frame(stage: Diagnostic.Stage, eye: SIMD3<Float>, anchor: SIMD3<Float>, target: SIMD3<Float>, aspect: Float,
                       previousForward: SIMD3<Float>, elapsed: Float)
        -> (target: SIMD3<Float>, forward: SIMD3<Float>, visible: Bool) {
        let requested = target - eye
        // Even when the requested target coincides with the held eye, never emit
        // a degenerate look-at target.
        let distance = max(1, simd_length(requested))
        let center = anchor + (proxy.lower + proxy.upper) * 0.5 - eye
        let maximumAngle = Self.maximumAimSpeed * min(elapsed, 1 / 30)
        let desired = limitedDirection(from: previousForward, toward: requested, angle: maximumAngle)
        let centered = limitedDirection(from: previousForward, toward: center, angle: maximumAngle)
        // Try the requested view first, then steer toward the proxy, then retain the
        // prior direction. Each candidate undergoes the same physical and frustum tests.
        for direction in [desired, centered, previousForward] {
            let aim = eye + direction * distance
            if let reason = visibilityFailure(eye: eye, anchor: anchor, target: aim, aspect: aspect) {
                reject(stage, reason, eye: eye, target: aim)
            } else {
                return (aim, direction, true)
            }
        }
        // An unframed but bounded aim is explicit; never call it visible merely because
        // the proxy is centered. Avoid a vertical look direction, which has no stable up vector.
        let fallback = simd_length(simd_cross(centered, SIMD3<Float>(0, 1, 0))) > 0.001 ? centered : previousForward
        return (eye + fallback * distance, fallback, false)
    }

    private func limitedDirection(from: SIMD3<Float>, toward: SIMD3<Float>, angle: Float) -> SIMD3<Float> {
        let length = simd_length(toward)
        guard length.isFinite, length > 0.001 else { return from }
        let desired = toward / length
        let separation = acos(simd_clamp(simd_dot(from, desired), -1, 1))
        guard separation.isFinite, separation > 0.00001 else { return from }
        if separation <= angle { return desired }
        var axis = simd_cross(from, desired)
        if simd_length(axis) < 0.00001 {
            axis = simd_cross(from, SIMD3<Float>(0, 1, 0))
            if simd_length(axis) < 0.00001 { axis = simd_cross(from, SIMD3<Float>(1, 0, 0)) }
        }
        return simd_normalize(simd_act(simd_quatf(angle: angle, axis: simd_normalize(axis)), from))
    }

    private func inputsValid(anchor: SIMD3<Float>, target: SIMD3<Float>, eye: SIMD3<Float>, aspect: Float) -> Bool {
        let plan = SIMD2<Float>(target.x - anchor.x, target.z - anchor.z)
        let length = simd_length(plan)
        return (0..<3).allSatisfy { (-2048...2048).contains(anchor[$0]) && (-2048...2048).contains(target[$0])
            && (-2048...2048).contains(eye[$0]) } && (0.25...4).contains(aspect) && length.isFinite && length > 0.001
    }

    private func eyeFailure(_ eye: SIMD3<Float>) -> Diagnostic.Reason? {
        let plan = SIMD2<Float>(eye.x, eye.z)
        if let index = walls.firstIndex(where: { $0.contains(plan, margin: clearance) }) {
            return .eyeClearance(.wall(index))
        }
        return segmentFailure(eye, eye, padding: clearance, blocked: Diagnostic.Reason.eyeClearance)
    }

    private func wallFailure(from start: SIMD2<Float>, to end: SIMD2<Float>, distance: Float,
                             blocked: (Diagnostic.Obstacle) -> Diagnostic.Reason) -> Diagnostic.Reason? {
        if distance == 0 { return nil }
        let clip = FollowCamera.clip(from: start, toward: end, blockers: walls, padding: 0.15)
        guard clip.distance >= distance else {
            return clip.wall.map { blocked(.wall($0)) } ?? .invalidGeometry
        }
        return nil
    }

    private func sweepFailure(from: SIMD3<Float>, to: SIMD3<Float>) -> Diagnostic.Reason? {
        let start = SIMD2<Float>(from.x, from.z)
        let end = SIMD2<Float>(to.x, to.z)
        return eyeFailure(to)
            ?? wallFailure(from: start, to: end, distance: simd_distance(start, end), blocked: Diagnostic.Reason.sweptPath)
            ?? segmentFailure(from, to, padding: clearance, blocked: Diagnostic.Reason.sweptPath)
    }

    private func visibilityFailure(eye: SIMD3<Float>, anchor: SIMD3<Float>, target: SIMD3<Float>,
                                   aspect: Float) -> Diagnostic.Reason? {
        if let reason = eyeFailure(eye) { return reason }
        let eyePlan = SIMD2<Float>(eye.x, eye.z)
        let anchorPlan = SIMD2<Float>(anchor.x, anchor.z)
        let anchorDistance = simd_distance(eyePlan, anchorPlan)
        guard anchorDistance.isFinite else { return .invalidGeometry }
        if let reason = wallFailure(from: eyePlan, to: anchorPlan, distance: anchorDistance,
                                    blocked: Diagnostic.Reason.anchorLine) { return reason }
        let direction = target - eye
        let length = simd_length(direction)
        guard length.isFinite, length > 0.001 else { return .invalidGeometry }
        let forward = direction / length
        let sideVector = simd_cross(forward, SIMD3<Float>(0, 1, 0))
        let sideLength = simd_length(sideVector)
        guard sideLength.isFinite, sideLength > 0.001 else { return .invalidGeometry }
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
                  abs(simd_dot(side, relative)) <= depth * tangent * aspect else {
                return .outsideFrustum(sample: sample)
            }
            func blocked(_ obstacle: Diagnostic.Obstacle) -> Diagnostic.Reason {
                .proxyLine(sample: sample, obstacle: obstacle)
            }
            if let reason = segmentFailure(eye, point, padding: 0, blocked: blocked) { return reason }
            let end = SIMD2<Float>(point.x, point.z)
            let distance = simd_distance(eyePlan, end)
            guard distance.isFinite else { return .invalidGeometry }
            if let reason = wallFailure(from: eyePlan, to: end, distance: distance, blocked: blocked) { return reason }
        }
        return nil
    }

    /// Conservative segment/box test, including endpoints and padded boundaries.
    private func segmentFailure(_ start: SIMD3<Float>, _ end: SIMD3<Float>, padding: Float,
                                blocked: (Diagnostic.Obstacle) -> Diagnostic.Reason) -> Diagnostic.Reason? {
        let delta = end - start
        guard (0..<3).allSatisfy({ delta[$0].isFinite }) else { return .invalidGeometry }
        for (index, volume) in occluders.volumes.enumerated() {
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
            if intersects { return blocked(.occluder(index)) }
        }
        return nil
    }
}
