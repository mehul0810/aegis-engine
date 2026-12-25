import Foundation

/// Optional silent-listener animation. The game supplies currently resolved
/// participants, local neutral-frame targets, and social priorities. This
/// primitive owns no dialogue, world sensing, rig, or locomotion resources.
public struct ConversationAttention: Sendable {
    public struct JointResponse: Sendable {
        /// Positive yaw/pitch limits, in radians, around the authored neutral pose.
        public let limits: SIMD2<Float>
        /// Time constant in seconds; smaller means a faster response.
        public let seconds: Float

        public init?(limits: SIMD2<Float>, seconds: Float) {
            guard limits.x > 0, limits.x <= Float.pi / 2,
                  limits.y > 0, limits.y <= Float.pi / 2,
                  (0.01...5).contains(seconds) else { return nil }
            self.limits = limits
            self.seconds = seconds
        }
    }

    public struct Profile: Sendable {
        public let ticksPerSecond: Int
        public let maximumCandidates: Int
        public let switchHoldTicks, interruptionLifetimeTicks: UInt64
        public let switchMargin: Float
        public let eyes, head, torso: JointResponse
        public let headShare, torsoShare: Float
        public let fullDistance, reducedDistance: Float
        public let reducedStride: UInt64

        public init?(ticksPerSecond: Int, maximumCandidates: Int,
                     switchHoldTicks: UInt64, interruptionLifetimeTicks: UInt64,
                     switchMargin: Float, eyes: JointResponse, head: JointResponse, torso: JointResponse,
                     headShare: Float, torsoShare: Float,
                     fullDistance: Float, reducedDistance: Float, reducedStride: UInt64) {
            guard (1...240).contains(ticksPerSecond), (1...64).contains(maximumCandidates),
                  switchHoldTicks > 0, switchHoldTicks <= UInt64(ticksPerSecond) * 10,
                  interruptionLifetimeTicks > switchHoldTicks,
                  interruptionLifetimeTicks <= UInt64(ticksPerSecond) * 10,
                  switchMargin > 0, switchMargin < 1,
                  (0...1).contains(headShare), (0...1).contains(torsoShare),
                  eyes.seconds <= head.seconds, head.seconds <= torso.seconds,
                  eyes.limits.x + head.limits.x + torso.limits.x <= Float.pi,
                  eyes.limits.y + head.limits.y + torso.limits.y <= Float.pi / 2,
                  fullDistance >= 0, reducedDistance > fullDistance, reducedDistance.isFinite,
                  (2...32).contains(reducedStride) else { return nil }
            self.ticksPerSecond = ticksPerSecond
            self.maximumCandidates = maximumCandidates
            self.switchHoldTicks = switchHoldTicks
            self.interruptionLifetimeTicks = interruptionLifetimeTicks
            self.switchMargin = switchMargin
            self.eyes = eyes
            self.head = head
            self.torso = torso
            self.headShare = headShare
            self.torsoShare = torsoShare
            self.fullDistance = fullDistance
            self.reducedDistance = reducedDistance
            self.reducedStride = reducedStride
        }
    }

    public struct Candidate: Sendable {
        public let id: UInt64
        public let angles: SIMD2<Float>
        public let priority: Float
        fileprivate let interruptionTick: UInt64?

        private init?(id: UInt64, angles: SIMD2<Float>, priority: Float, interruptionTick: UInt64?) {
            guard id != 0, (-Float.pi...Float.pi).contains(angles.x),
                  (-Float.pi / 2...Float.pi / 2).contains(angles.y),
                  (0...1).contains(priority) else { return nil }
            self.id = id
            self.angles = angles
            self.priority = priority
            self.interruptionTick = interruptionTick
        }

        /// The currently audible/active turn; omit interrupted or completed
        /// lines. A speaking participant can be absent from the candidate set
        /// when their lifetime or visibility is no longer resolved by the game.
        public static func speaker(id: UInt64, angles: SIMD2<Float>, priority: Float,
                                   playback: DialoguePlayback) -> Candidate? {
            guard playback.caption != nil else { return nil }
            return Candidate(id: id, angles: angles, priority: priority, interruptionTick: nil)
        }

        /// A game-resolved momentary distraction derived from NPC perception.
        /// Retain the original observation timestamp during the glance rather
        /// than refreshing it while the same stimulus persists.
        public static func interruption(observation: NPCDecision.Memory, angles: SIMD2<Float>,
                                        priority: Float) -> Candidate? {
            guard (0...1).contains(observation.strength) else { return nil }
            return Candidate(id: observation.id, angles: angles, priority: priority,
                             interruptionTick: observation.observedAt)
        }
    }

    public struct Sample: Equatable, Sendable {
        public let targetID: UInt64?
        /// Joint-local additive yaw/pitch offsets in radians, not world rotations.
        public let eyes, head, torso: SIMD2<Float>
        public let normalizedGaze: SIMD2<Float>
        public let reduced: Bool
        /// Priority evaluations on this tick; bounded lifetime checks still run
        /// every tick even on the reduced path.
        public let targetEvaluations: Int

        /// Integrate with the existing facial tracks while preserving authored
        /// blink/brow/smile expression. Apply only while using a silent-listener rig;
        /// a speaking character uses its ordinary FacialPerformance sample.
        public func silentFace(over authored: FacialPerformance.Sample) -> FacialPerformance.Sample {
            FacialPerformance.Sample(gaze: normalizedGaze, blink: authored.blink,
                                     smile: authored.smile, brow: authored.brow, jaw: 0, round: 0)
        }
    }

    private let profile: Profile
    private let listenerID: UInt64
    private let eyeAlpha, headAlpha, torsoAlpha: Float
    private var lastTick: UInt64?
    private var targetID: UInt64?
    private var pendingID: UInt64?
    private var pendingSince: UInt64 = 0
    private var reduced = false
    private var eyes: SIMD2<Float> = .zero
    private var head: SIMD2<Float> = .zero
    private var torso: SIMD2<Float> = .zero

    public init?(listenerID: UInt64, profile: Profile) {
        guard listenerID != 0 else { return nil }
        self.listenerID = listenerID
        self.profile = profile
        func coefficient(_ joint: JointResponse) -> Float {
            Float(-expm1(-1 / (Double(profile.ticksPerSecond) * Double(joint.seconds))))
        }
        eyeAlpha = coefficient(profile.eyes)
        headAlpha = coefficient(profile.head)
        torsoAlpha = coefficient(profile.torso)
    }

    /// Advance exactly once per consecutive simulation tick. Candidates must
    /// be ordered by unique, increasing stable IDs, excluding the listener.
    /// This makes tie resolution deterministic without sorting/allocating in
    /// the simulation loop. A game should omit despawned or otherwise invalid
    /// targets; this controller never retains their positions or references.
    /// Invalid inputs leave state unchanged. A camera cut refreshes priority
    /// without snapping the pose. For a render sample use a copy of state.
    public mutating func advance(tick: UInt64, listening: Bool, candidates: [Candidate],
                                 distanceMetres: Float, cut: Bool = false) -> Sample? {
        guard distanceMetres.isFinite, distanceMetres >= 0,
              candidates.count <= profile.maximumCandidates else { return nil }
        if let lastTick {
            guard tick > lastTick, tick - lastTick == 1 else { return nil }
        }
        var previousID: UInt64 = 0
        var current: Candidate?
        var pending: Candidate?
        for candidate in candidates {
            guard candidate.id > previousID, candidate.id != listenerID,
                  candidate.interruptionTick.map({ $0 <= tick }) ?? true else { return nil }
            previousID = candidate.id
            guard listening, eligible(candidate, at: tick) else { continue }
            if candidate.id == targetID { current = candidate }
            if candidate.id == pendingID { pending = candidate }
        }

        let nextReduced = distanceMetres > (reduced && !cut ? profile.fullDistance : profile.reducedDistance)
        // Stable listener identities stagger expensive choice evaluation in far views.
        // Always rescore if the held participant expired, even between refreshes.
        let refresh = !nextReduced || !reduced || cut || current == nil
            || tick % profile.reducedStride == listenerID % profile.reducedStride
        var evaluations = 0
        if !listening {
            current = nil
            pendingID = nil
        } else if refresh {
            var best: Candidate?
            for candidate in candidates where eligible(candidate, at: tick) {
                evaluations += 1
                if best.map({ candidate.priority > $0.priority }) ?? true { best = candidate }
            }
            if let held = current, let best, best.id != held.id,
               best.priority - held.priority >= profile.switchMargin {
                if pendingID != best.id {
                    pendingID = best.id
                    pendingSince = tick
                } else if tick - pendingSince >= profile.switchHoldTicks {
                    current = best
                    pendingID = nil
                }
            } else {
                if current == nil { current = best }
                pendingID = nil
            }
        } else if let held = current, let pending,
                  pending.priority - held.priority >= profile.switchMargin {
            // Continue the dwell only for continuously eligible competitors.
        } else {
            pendingID = nil
        }
        targetID = current?.id
        reduced = nextReduced
        lastTick = tick

        let aim = current?.angles ?? .zero
        torso = approach(torso, aim * profile.torsoShare, limits: profile.torso.limits, alpha: torsoAlpha)
        head = approach(head, (aim - torso) * profile.headShare, limits: profile.head.limits, alpha: headAlpha)
        // Eyes lead the slower head and torso; their target is the residual,
        // not an independent copy of the full desired direction.
        eyes = approach(eyes, aim - torso - head, limits: profile.eyes.limits, alpha: eyeAlpha)
        return Sample(targetID: targetID, eyes: eyes, head: head, torso: torso,
                      normalizedGaze: eyes / profile.eyes.limits, reduced: reduced,
                      targetEvaluations: evaluations)
    }

    private func eligible(_ candidate: Candidate, at tick: UInt64) -> Bool {
        guard candidate.priority > 0 else { return false }
        return candidate.interruptionTick.map { tick - $0 < profile.interruptionLifetimeTicks } ?? true
    }

    private func approach(_ value: SIMD2<Float>, _ target: SIMD2<Float>,
                          limits: SIMD2<Float>, alpha: Float) -> SIMD2<Float> {
        var result = SIMD2<Float>.zero
        for axis in 0..<2 {
            let bounded = max(-limits[axis], min(limits[axis], target[axis]))
            let next = value[axis] + (bounded - value[axis]) * alpha
            result[axis] = abs(next) < 0.000_001 && bounded == 0 ? 0
                : max(-limits[axis], min(limits[axis], next))
        }
        return result
    }
}
