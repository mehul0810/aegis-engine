import simd

/// Kinematic, controller-owned recovery of a character after a physical pose.
/// The game supplies its accepted local physics pose, aligned recovery clips,
/// contact targets and optional support points. Ownership of collision,
/// physical bodies, root placement and final controller transfer stays external.
public struct SkeletalRecovery: Sendable {
    public struct Limits: Sendable {
        public let maximumRootTravelMetres: Double
        public let maximumRootSpeed: Double
        public let maximumJointAngularSpeed: Double
        public let maximumJointTranslationSpeed: Double
        public let positionToleranceMetres: Float
        public let angleToleranceRadians: Float
        public let minimumHandoffContacts: Int
        public let minimumProjectedSupportMarginMetres: Double?

        public init?(maximumRootTravelMetres: Double, maximumRootSpeed: Double,
                     maximumJointAngularSpeed: Double, positionToleranceMetres: Float,
                     angleToleranceRadians: Float, minimumHandoffContacts: Int,
                     minimumProjectedSupportMarginMetres: Double? = nil,
                     maximumJointTranslationSpeed: Double = 5) {
            guard maximumRootTravelMetres.isFinite, maximumRootTravelMetres >= 0,
                  (0.001...100).contains(maximumRootSpeed), (0.001...100).contains(maximumJointAngularSpeed),
                  (0.001...100).contains(maximumJointTranslationSpeed),
                  positionToleranceMetres.isFinite, positionToleranceMetres >= 0,
                  (0...Float.pi).contains(angleToleranceRadians), (1...2).contains(minimumHandoffContacts),
                  minimumProjectedSupportMarginMetres.map({ $0.isFinite && $0 >= 0 }) ?? true else { return nil }
            self.maximumRootTravelMetres = maximumRootTravelMetres
            self.maximumRootSpeed = maximumRootSpeed
            self.maximumJointAngularSpeed = maximumJointAngularSpeed
            self.maximumJointTranslationSpeed = maximumJointTranslationSpeed
            self.positionToleranceMetres = positionToleranceMetres
            self.angleToleranceRadians = angleToleranceRadians
            self.minimumHandoffContacts = minimumHandoffContacts
            self.minimumProjectedSupportMarginMetres = minimumProjectedSupportMarginMetres
        }
    }

    public enum Failure: Error, Equatable {
        case invalidRigOrClip, invalidStep, invalidPose, contactRefused, rootMotionRefused
        case angularMotionRefused(jointID: UInt32)
        case localMotionRefused(jointID: UInt32)
        case supportRefused, handoffNotReady, alreadyReady
    }

    public struct Step: Sendable {
        public let pose: Skeleton.Pose
        public let clipTime: Double
        public let readyForController: Bool
        public let contactCount: Int
        public let projectedSupportMarginMetres: Double?
    }

    private let body: SkeletalBody
    private let limits: Limits
    private let durations: [Double]
    private var player: SkeletalClipPlayer
    private var rootStart: SIMD3<Float>
    public private(set) var pose: Skeleton.Pose
    public private(set) var readyForController = false

    /// The clips and physical pose must use the same consumer-owned local
    /// skeleton frame. No root teleport or implicit world alignment occurs.
    public init(body: SkeletalBody, clips: [SkeletalClip], physicalPose: Skeleton.Pose,
                recoveryClip: Int, offset: Double = 0, fadeSeconds: Double, limits: Limits) throws {
        let rig = body.skeleton
        guard (2...256).contains(rig.joints.count),
              rig.joints.dropFirst().allSatisfy({ $0.parentIndex != nil }),
              body.sample(physicalPose) != nil,
              var player = SkeletalClipPlayer(skeleton: rig, clips: clips, wrap: .clamp,
                                                maximumClips: 32, maximumKeyframes: 8192),
              player.beginRecovery(from: physicalPose, clip: recoveryClip, at: offset, fadeSeconds: fadeSeconds)
        else { throw Failure.invalidRigOrClip }
        self.body = body
        self.limits = limits
        self.player = player
        durations = clips.map(\.durationSeconds)
        pose = physicalPose
        rootStart = physicalPose.locals[0].translation
    }

    /// Advance from the last accepted animation state, fit up to two
    /// declared contacts using the body's established solver, and check the
    /// actual published pose before accepting the tick. A rejected candidate
    /// leaves playback, elapsed fade and visible pose unchanged.
    @discardableResult
    public mutating func advance(seconds: Double, contacts: [SkeletalBody.Contact] = [],
                                 supportPoints: [SIMD3<Float>] = []) throws -> Step {
        guard !readyForController else { throw Failure.alreadyReady }
        guard (0.000_001...0.1).contains(seconds), contacts.count <= 2, supportPoints.count <= 64,
              Set(contacts.map(\.landmarkID)).count == contacts.count else { throw Failure.invalidStep }
        var next = player
        guard next.advance(seconds: seconds) else { throw Failure.invalidPose }
        let candidate: Skeleton.Pose
        if contacts.isEmpty {
            candidate = next.pose
        } else {
            guard let fitted = body.fitting(next.pose, contacts: contacts,
                    positionToleranceMetres: limits.positionToleranceMetres,
                    angleToleranceRadians: limits.angleToleranceRadians) else { throw Failure.contactRefused }
            candidate = fitted
        }
        guard let sample = body.sample(candidate) else { throw Failure.invalidPose }

        let root = SIMD3<Double>(candidate.locals[0].translation)
        guard simd_distance(root, SIMD3<Double>(rootStart)) <= limits.maximumRootTravelMetres,
              simd_distance(root, SIMD3<Double>(pose.locals[0].translation)) <= limits.maximumRootSpeed * seconds
        else { throw Failure.rootMotionRefused }

        // Bound the actual post-fit angular change, not merely the authored
        // fade weight; an abrupt IK correction must also pass this gate.
        for index in candidate.locals.indices {
            if index != 0 {
                let a = SIMD3<Double>(pose.locals[index].translation)
                let b = SIMD3<Double>(candidate.locals[index].translation)
                guard simd_distance(a, b) <= limits.maximumJointTranslationSpeed * seconds else {
                    throw Failure.localMotionRefused(jointID: body.skeleton.joints[index].id)
                }
            }
            let a = simd_quatd(vector: SIMD4<Double>(pose.locals[index].rotationXYZW))
            let b = simd_quatd(vector: SIMD4<Double>(candidate.locals[index].rotationXYZW))
            let relative = a.conjugate * b
            let angle = 2 * atan2(simd_length(relative.imag), abs(relative.real))
            guard angle <= limits.maximumJointAngularSpeed * seconds else {
                throw Failure.angularMotionRefused(jointID: body.skeleton.joints[index].id)
            }
        }

        let ready = !next.isTransitioning && next.timeSeconds >= durations[next.index]
        let margin = supportPoints.isEmpty ? nil : sample.supportMargin(contacts: supportPoints)
        guard supportPoints.isEmpty || margin != nil else { throw Failure.supportRefused }
        if ready {
            guard contacts.count >= limits.minimumHandoffContacts else { throw Failure.handoffNotReady }
            if let required = limits.minimumProjectedSupportMarginMetres {
                guard let margin, margin >= required else { throw Failure.supportRefused }
            }
        }

        player = next
        pose = candidate
        readyForController = ready
        return .init(pose: pose, clipTime: next.timeSeconds, readyForController: ready,
                     contactCount: contacts.count, projectedSupportMarginMetres: margin)
    }

    /// Interrupt a recovery or redirect it when an interaction changes.
    /// Start the existing clip player fade from the actual last emitted
    /// (possibly contact-corrected) pose, rather than from stale raw keys.
    /// The game owns target alignment and may keep the prior state on refusal.
    public mutating func redirect(to clip: Int, offset: Double = 0, fadeSeconds: Double) throws {
        var next = player
        guard next.beginRecovery(from: pose, clip: clip, at: offset, fadeSeconds: fadeSeconds) else {
            throw Failure.invalidRigOrClip
        }
        player = next
        rootStart = pose.locals[0].translation
        readyForController = false
    }
}
