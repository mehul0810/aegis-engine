import simd

/// Opt-in kinematic grip for game-owned, rigid, moving everyday props.
/// The consumer owns object lifetime, collision, contact confirmation and
/// physical attachment. A fitted animation pose does not attach an object.
public struct MovingPropGrip: Sendable {
    public struct PropFrame: Sendable {
        public let id: UInt64
        public let position: SIMD3<Float>
        public let orientationXYZW: SIMD4<Float>

        /// Rigid prop pose in the same local skeleton frame as the arm.
        public init?(id: UInt64, position: SIMD3<Float>, orientationXYZW: SIMD4<Float>) {
            guard id != 0, let frame = Skeleton.Transform(translation: position,
                                                           rotationXYZW: orientationXYZW) else { return nil }
            self.id = id
            self.position = frame.translation
            self.orientationXYZW = frame.rotationXYZW
        }

        fileprivate var rotation: simd_quatf { simd_quatf(vector: orientationXYZW) }
        fileprivate func point(_ local: SIMD3<Float>) -> SIMD3<Float> { position + rotation.act(local) }
    }

    /// Authored bend of a third joint about a unit axis in its local rest frame.
    /// The first two joints remain responsible for reaching the prop.
    public struct TipBend: Sendable {
        public let axis: SIMD3<Float>
        public let radians: Float

        public init?(axis: SIMD3<Float>, radians: Float) {
            guard abs(simd_length_squared(axis) - 1) <= 1e-5,
                  (-Float.pi / 2...Float.pi / 2).contains(radians) else { return nil }
            self.axis = simd_normalize(axis)
            self.radians = radians
        }
    }

    public struct DigitAnchor: Sendable {
        public let distal: Int
        public let pad, propPoint, palmBendDirection: SIMD3<Float>
        /// Limits on the two solved links at the fitted endpoint. Bind
        /// SkeletalBody joint limits for bounds throughout a transition.
        public let maximumAngles: SIMD2<Float>
        public let tipBend: TipBend?

        /// Pad and bend axes match Skeleton.DigitContact; propPoint stays in
        /// the object's authored local frame, including while it turns.
        public init?(distal: Int, pad: SIMD3<Float>, propPoint: SIMD3<Float>,
                     palmBendDirection: SIMD3<Float>, maximumAngles: SIMD2<Float>) {
            self.init(distal: distal, pad: pad, propPoint: propPoint, palmBendDirection: palmBendDirection,
                      maximumAngles: maximumAngles, tipBend: nil)
        }

        /// With a bend, distal names the third joint and pad is in that
        /// joint's coordinates. maximumAngles still limits the first two.
        public init?(distal: Int, pad: SIMD3<Float>, propPoint: SIMD3<Float>,
                     palmBendDirection: SIMD3<Float>, maximumAngles: SIMD2<Float>, tipBend: TipBend?) {
            guard Skeleton.DigitContact(distal: distal, pad: pad, goal: propPoint,
                bendDirection: palmBendDirection, maximumAngles: maximumAngles) != nil else { return nil }
            self.distal = distal
            self.pad = pad
            self.propPoint = propPoint
            self.palmBendDirection = palmBendDirection
            self.maximumAngles = maximumAngles
            self.tipBend = tipBend
        }
    }

    /// Fold the fixed tip into the second link once at binding time.
    /// Keep the original anchor for measuring the actual returned pose.
    private struct BoundDigit: Sendable {
        let anchor: DigitAnchor
        let second: Int
        let reachPad: SIMD3<Float>
        let tip: Skeleton.Transform?

        init?(_ anchor: DigitAnchor, rig: Skeleton) {
            guard rig.joints.indices.contains(anchor.distal) else { return nil }
            self.anchor = anchor
            if let bend = anchor.tipBend {
                let joint = rig.joints[anchor.distal]
                let rest = joint.restLocal
                guard let parent = joint.parentIndex, simd_length_squared(rest.translation).isNormal
                else { return nil }
                // Re-normalizing a locked bind can move it off its exact axis.
                let local: Skeleton.Transform
                if bend.radians == 0 {
                    local = rest
                } else {
                    let delta = simd_quatf(angle: bend.radians, axis: bend.axis)
                    let turn = simd_quatf(vector: rest.rotationXYZW) * delta
                    guard let bent = Skeleton.Transform(translation: rest.translation, rotationXYZW: turn.vector)
                    else { return nil }
                    local = bent
                }
                second = parent
                tip = local
                reachPad = local.translation + simd_quatf(vector: local.rotationXYZW).act(anchor.pad)
                guard simd_length_squared(reachPad).isNormal else { return nil }
            } else {
                second = anchor.distal
                tip = nil
                reachPad = anchor.pad
            }
        }
    }

    public enum Phase: Sendable, Equatable { case idle, acquiring, held, releasing }
    public enum ReleaseReason: Sendable, Equatable { case targetUnavailable, infeasibleContact, invalidBlend }

    public struct Errors: Sendable, Equatable {
        public let palmMetres, maximumPadMetres: Double
        public let wristRadians: Double
    }

    public struct Sample: Sendable {
        public let pose: Skeleton.Pose
        public let phase: Phase
        /// Nil immediately on release, even while the visual pose fades.
        public let targetID: UInt64?
        /// Measured on the returned pose, not an unblended target.
        /// Absent when there is no current, successfully resolved target.
        public let errors: Errors?
        public let releaseReason: ReleaseReason?
    }

    private let body: SkeletalBody
    private let palmLandmark: UInt32
    private let palm, armRoot: Int
    private let propPalmPoint: SIMD3<Float>
    private let propPalmOrientation: SIMD4<Float>
    private let digits: [BoundDigit]
    private let palmTolerance, padTolerance, angleTolerance: Float
    private let acquireTicks, releaseTicks: Int

    public private(set) var phase: Phase = .idle
    private var targetID: UInt64?
    private var lastTick: UInt64?
    private var acquireProgress = 0
    private var releaseProgress = 0
    // One bounded pose, retained only for an active grip or opening fade.
    private var lastContactPose: Skeleton.Pose?
    private var releaseReason: ReleaseReason?

    public init?(body: SkeletalBody, palmLandmark: UInt32, propPalmPoint: SIMD3<Float>,
                 propPalmOrientationXYZW: SIMD4<Float>, digits: [DigitAnchor],
                 palmToleranceMetres: Float, padToleranceMetres: Float,
                 wristToleranceRadians: Float, acquireTicks: Int, releaseTicks: Int) {
        let rig = body.skeleton
        guard rig.joints.count <= 256, (1...5).contains(digits.count),
              (1...240).contains(acquireTicks), (1...240).contains(releaseTicks),
              (0...0.1).contains(palmToleranceMetres), (0...0.1).contains(padToleranceMetres),
              (0...Float.pi).contains(wristToleranceRadians),
              let relativePalm = Skeleton.Transform(translation: propPalmPoint,
                                                    rotationXYZW: propPalmOrientationXYZW),
              let marker = body.landmarks.first(where: { $0.id == palmLandmark }),
              let palm = rig.joints.firstIndex(where: { $0.id == marker.jointID }),
              let elbow = rig.joints[palm].parentIndex, let root = rig.joints[elbow].parentIndex
        else { return nil }
        var bases = Set<Int>()
        var bound = [BoundDigit]()
        for digit in digits {
            guard let binding = BoundDigit(digit, rig: rig),
                  let base = rig.joints[binding.second].parentIndex,
                  rig.joints[base].parentIndex == palm, bases.insert(base).inserted else { return nil }
            bound.append(binding)
        }
        self.body = body
        self.palmLandmark = palmLandmark
        self.palm = palm
        armRoot = root
        self.propPalmPoint = relativePalm.translation
        propPalmOrientation = relativePalm.rotationXYZW
        self.digits = bound.sorted { $0.anchor.distal < $1.anchor.distal }
        palmTolerance = palmToleranceMetres
        padTolerance = padToleranceMetres
        angleTolerance = wristToleranceRadians
        self.acquireTicks = acquireTicks
        self.releaseTicks = releaseTicks
    }

    /// A new active binding is explicit. Opening or a failed contact cannot
    /// silently acquire a different object. Wait for idle before beginning again.
    @discardableResult
    public mutating func begin(targetID: UInt64) -> Bool {
        guard phase == .idle, targetID != 0 else { return false }
        phase = .acquiring
        self.targetID = targetID
        acquireProgress = 0
        releaseReason = nil
        return true
    }

    /// Supply the live prop pose (nil to release) and the current animation
    /// pose on every consecutive simulation tick, including distant views.
    /// Recompute both palm and all digit endpoints from the authored anchors.
    /// No handle, object position, or gameplay attachment survives release.
    /// Invalid base poses/ticks reject without consuming the state.
    public mutating func advance(tick: UInt64, base: Skeleton.Pose, target: PropFrame?,
                                 armBendDirection: SIMD3<Float>) -> Sample? {
        guard body.sample(base) != nil,
              armBendDirection.indices.allSatisfy({ armBendDirection[$0].isFinite }) else { return nil }
        if let lastTick { guard tick > lastTick, tick - lastTick == 1 else { return nil } }
        lastTick = tick
        if phase == .idle {
            return Sample(pose: base, phase: .idle, targetID: nil, errors: nil, releaseReason: nil)
        }
        if phase == .releasing { return opening(base) }
        guard let target, target.id == targetID else {
            return startOpening(base, reason: .targetUnavailable)
        }
        guard let endpoint = fitting(base, target: target, armBendDirection: armBendDirection) else {
            return startOpening(base, reason: .infeasibleContact)
        }
        acquireProgress = min(acquireTicks, acquireProgress + 1)
        let pose: Skeleton.Pose
        let result: SkeletalBody.Sample
        if acquireProgress == acquireTicks {
            // The endpoint leaves unrelated joints untouched. Avoid repeating
            // the whole-rig sample and blending at the steady held endpoint.
            pose = endpoint.pose
            result = endpoint.sample
        } else {
            let weight = smooth(Float(acquireProgress) / Float(acquireTicks))
            guard let blended = body.skeleton.blendedPose(from: base, to: endpoint.pose,
                subtreeRoot: armRoot, weight: weight), let sampled = body.sample(blended) else {
                return startOpening(base, reason: .invalidBlend)
            }
            pose = blended
            result = sampled
        }
        guard let errors = measure(result, target: target) else {
            return startOpening(base, reason: .invalidBlend)
        }
        if acquireProgress == acquireTicks {
            guard errors.palmMetres <= Double(palmTolerance),
                  errors.maximumPadMetres <= Double(padTolerance),
                  errors.wristRadians <= Double(angleTolerance) else {
                return startOpening(base, reason: .infeasibleContact)
            }
            phase = .held
        }
        lastContactPose = pose
        return Sample(pose: pose, phase: phase, targetID: targetID, errors: errors, releaseReason: nil)
    }

    private func fitting(_ base: Skeleton.Pose, target: PropFrame,
                         armBendDirection: SIMD3<Float>) -> (pose: Skeleton.Pose, sample: SkeletalBody.Sample)? {
        let rig = body.skeleton
        let wrist = target.rotation * simd_quatf(vector: propPalmOrientation)
        guard let contact = SkeletalBody.Contact(landmarkID: palmLandmark,
            target: target.point(propPalmPoint), orientationXYZW: wrist.vector,
            bendDirection: armBendDirection),
            let hand = body.fitting(base, contacts: [contact], positionToleranceMetres: palmTolerance,
                                    angleToleranceRadians: angleTolerance),
            let globals = rig.globalMatrices(for: hand) else { return nil }
        let matrix = globals[palm]
        let p = matrix.columns.3
        let inverse = simd_quatf(matrix).inverse
        var contacts = [Skeleton.DigitContact]()
        contacts.reserveCapacity(digits.count)
        var locals = hand.locals
        for binding in digits {
            let digit = binding.anchor
            if let tip = binding.tip {
                guard locals[digit.distal].translation == tip.translation else { return nil }
                locals[digit.distal] = tip
            }
            let goal = inverse.act(target.point(digit.propPoint) - SIMD3(p.x, p.y, p.z))
            guard let request = Skeleton.DigitContact(distal: binding.second, pad: binding.reachPad, goal: goal,
                bendDirection: digit.palmBendDirection, maximumAngles: digit.maximumAngles) else { return nil }
            contacts.append(request)
        }
        // Reuse the bounded analytic solver and the same bound body limits on
        // the combined wrist/finger pose before publication.
        guard let prepared = rig.pose(localTransforms: locals),
              let fitted = rig.fittingDigits(prepared, palm: palm, contacts: contacts, toleranceMetres: padTolerance),
              let sampled = body.sample(fitted) else { return nil }
        return (fitted, sampled)
    }

    private func measure(_ result: SkeletalBody.Sample, target: PropFrame) -> Errors? {
        guard let point = result.landmarks[palmLandmark]?.point else { return nil }
        let palmError = simd_distance(SIMD3<Double>(point), SIMD3<Double>(target.point(propPalmPoint)))
        var padError = 0.0
        for binding in digits {
            let digit = binding.anchor
            let actual = result.globals[digit.distal] * SIMD4(digit.pad, 1)
            let error = simd_distance(SIMD3<Double>(Double(actual.x), Double(actual.y), Double(actual.z)),
                                      SIMD3<Double>(target.point(digit.propPoint)))
            guard error.isFinite else { return nil }
            padError = max(padError, error)
        }
        let wrist = simd_quatf(result.globals[palm])
        let expected = target.rotation * simd_quatf(vector: propPalmOrientation)
        let delta = simd_quatd(vector: SIMD4<Double>(wrist.vector)).conjugate
            * simd_quatd(vector: SIMD4<Double>(expected.vector))
        let angle = 2 * atan2(simd_length(delta.imag), abs(delta.real))
        guard palmError.isFinite, angle.isFinite else { return nil }
        return Errors(palmMetres: palmError, maximumPadMetres: padError, wristRadians: angle)
    }

    private mutating func startOpening(_ base: Skeleton.Pose, reason: ReleaseReason) -> Sample {
        targetID = nil
        releaseReason = reason
        releaseProgress = 0
        phase = .releasing
        return opening(base)
    }

    private mutating func opening(_ base: Skeleton.Pose) -> Sample {
        releaseProgress += 1
        let weight = 1 - smooth(Float(min(releaseProgress, releaseTicks)) / Float(releaseTicks))
        if let lastContactPose, weight > 0,
           let pose = body.skeleton.blendedPose(from: base, to: lastContactPose, subtreeRoot: armRoot, weight: weight),
           body.sample(pose) != nil {
            return Sample(pose: pose, phase: .releasing, targetID: nil, errors: nil, releaseReason: releaseReason)
        }
        // The validated animation base remains the safe fallback if a blend
        // violates a bound limit. Never hold an invalid or departed target.
        if lastContactPose != nil && weight > 0 { releaseReason = .invalidBlend }
        let reason = releaseReason
        lastContactPose = nil
        phase = .idle
        releaseReason = nil
        return Sample(pose: base, phase: .idle, targetID: nil, errors: nil, releaseReason: reason)
    }

    private func smooth(_ value: Float) -> Float { value * value * (3 - 2 * value) }
}
