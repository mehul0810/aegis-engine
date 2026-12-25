import simd

/// Pure-Core deterministic layered, interruptible animation graph with cross-fade
/// blending, upper/lower body masking, and analytic two-bone IK foot-locking solver.
public struct AnimationGraph: Sendable {
    public struct BonePose: Equatable, Sendable {
        public var position: SIMD3<Float>
        public var rotation: simd_quatf

        public init(position: SIMD3<Float>, rotation: simd_quatf = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)) {
            self.position = position
            self.rotation = rotation
        }

        public static func lerp(_ a: BonePose, _ b: BonePose, t: Float) -> BonePose {
            let s = min(max(t, 0), 1)
            return BonePose(
                position: a.position * (1 - s) + b.position * s,
                rotation: simd_slerp(a.rotation, b.rotation, s)
            )
        }
    }

    public struct Transition: Equatable, Sendable {
        public let fromState: String
        public let toState: String
        public let durationSeconds: Float
        public private(set) var elapsedSeconds: Float = 0

        public var progress: Float {
            durationSeconds > 1e-5 ? min(max(elapsedSeconds / durationSeconds, 0), 1) : 1
        }

        public var isComplete: Bool { progress >= 1 }

        public init(from: String, to: String, durationSeconds: Float) {
            self.fromState = from
            self.toState = to
            self.durationSeconds = max(durationSeconds, 0)
        }

        public mutating func advance(_ dt: Float) {
            elapsedSeconds = min(elapsedSeconds + max(dt, 0), durationSeconds)
        }
    }

    public struct OneShotAction: Equatable, Sendable {
        public let name: String
        public let durationSeconds: Float
        public let blendInSeconds: Float
        public let blendOutSeconds: Float
        public let boneMask: Set<Int>
        public private(set) var elapsedSeconds: Float = 0

        public var isFinished: Bool { elapsedSeconds >= durationSeconds }

        public var weight: Float {
            if isFinished { return 0 }
            let inW = blendInSeconds > 1e-5 ? min(elapsedSeconds / blendInSeconds, 1) : 1
            let remaining = durationSeconds - elapsedSeconds
            let outW = blendOutSeconds > 1e-5 ? min(remaining / blendOutSeconds, 1) : 1
            return min(max(min(inW, outW), 0), 1)
        }

        public init(name: String, durationSeconds: Float,
                    blendInSeconds: Float = 0.08, blendOutSeconds: Float = 0.12,
                    boneMask: Set<Int>) {
            self.name = name
            self.durationSeconds = max(durationSeconds, 0)
            self.blendInSeconds = max(blendInSeconds, 0)
            self.blendOutSeconds = max(blendOutSeconds, 0)
            self.boneMask = boneMask
        }

        public mutating func advance(_ dt: Float) {
            elapsedSeconds += max(dt, 0)
        }
    }

    public private(set) var currentState: String
    public private(set) var activeTransition: Transition?
    public private(set) var activeOneShot: OneShotAction?
    public private(set) var stateTime: Float = 0

    public init(initialState: String) {
        self.currentState = initialState
    }

    public mutating func transition(to nextState: String, durationSeconds: Float = 0.2) {
        guard nextState != currentState else { return }
        activeTransition = Transition(from: currentState, to: nextState, durationSeconds: durationSeconds)
        currentState = nextState
        stateTime = 0
    }

    /// Triggers an interruptible upper/lower-body one-shot (e.g., grab, wave, stagger).
    public mutating func playOneShot(_ action: OneShotAction) {
        activeOneShot = action
    }

    public mutating func cancelOneShot() {
        activeOneShot = nil
    }

    public mutating func step(deltaSeconds dt: Float) {
        let clamped = max(dt, 0)
        stateTime += clamped
        if var t = activeTransition {
            t.advance(clamped)
            activeTransition = t.isComplete ? nil : t
        }
        if var action = activeOneShot {
            action.advance(clamped)
            activeOneShot = action.isFinished ? nil : action
        }
    }

    /// Evaluates blended pose combining base cross-fade and masked one-shot layer.
    public func evaluate(fromPose: [BonePose],
                         toPose: [BonePose],
                         oneShotPose: [BonePose]? = nil) -> [BonePose] {
        let count = min(fromPose.count, toPose.count)
        let baseWeight = activeTransition?.progress ?? 1.0
        var out: [BonePose] = []
        out.reserveCapacity(count)
        for i in 0..<count {
            var pose = BonePose.lerp(fromPose[i], toPose[i], t: baseWeight)
            if let action = activeOneShot, action.boneMask.contains(i),
               let shot = oneShotPose, i < shot.count {
                pose = BonePose.lerp(pose, shot[i], t: action.weight)
            }
            out.append(pose)
        }
        return out
    }

    /// Analytic two-bone IK solver (hip/knee/ankle or shoulder/elbow/wrist) preventing
    /// foot sliding or floor penetration when locked to a world-space contact target.
    public static func solveTwoBoneIK(root: SIMD3<Float>,
                                      upperLength: Float,
                                      lowerLength: Float,
                                      target: SIMD3<Float>,
                                      poleDirection: SIMD3<Float>) -> (mid: SIMD3<Float>, end: SIMD3<Float>) {
        let a = max(upperLength, 1e-4)
        let b = max(lowerLength, 1e-4)
        let toTarget = target - root
        let rawDist = simd_length(toTarget)
        let minReach = abs(a - b) + 1e-4
        let maxReach = (a + b) - 1e-4
        let dist = min(max(rawDist, minReach), maxReach)
        let dir = rawDist > 1e-6 ? toTarget / rawDist : SIMD3(0, -1, 0)

        // Law of cosines for knee/elbow joint position.
        let cosAngle = min(max((a * a + dist * dist - b * b) / (2 * a * dist), -1), 1)
        let sinAngle = sqrt(max(1 - cosAngle * cosAngle, 0))

        // Orthonormalize pole direction perpendicular to dir.
        let proj = poleDirection - dir * simd_dot(poleDirection, dir)
        let bendDir = simd_length_squared(proj) > 1e-8 ? simd_normalize(proj) : SIMD3(0, 0, 1)

        let mid = root + dir * (a * cosAngle) + bendDir * (a * sinAngle)
        let end = root + dir * dist
        return (mid, end)
    }
}
