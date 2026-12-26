import AegisCore
import Foundation
import simd

extension SkinnedMeshPack {
    /// Frozen world-independent, skeleton-space target for a consumer-owned
    /// landmark at one explicit clip time. No contact correction is implied.
    public struct RetargetContactCheck: Sendable {
        public let timeSeconds: Double
        public let landmarkID: UInt32
        public let targetMetres: SIMD3<Float>
        public let maximumDistanceMetres: Double
        public let targetAxis: SIMD3<Float>?
        public let maximumAxisAngleRadians: Double?

        public init(timeSeconds: Double, landmarkID: UInt32, targetMetres: SIMD3<Float>,
                    maximumDistanceMetres: Double, targetAxis: SIMD3<Float>? = nil,
                    maximumAxisAngleRadians: Double? = nil) {
            self.timeSeconds = timeSeconds
            self.landmarkID = landmarkID
            self.targetMetres = targetMetres
            self.maximumDistanceMetres = maximumDistanceMetres
            self.targetAxis = targetAxis
            self.maximumAxisAngleRadians = maximumAxisAngleRadians
        }
    }

    public enum RetargetRejection: Error, Equatable {
        case incompatibleMappingOrBudget
        case invalidContact(index: Int)
        case missedContact(index: Int)
    }

    /// Retarget into an existing consumer-owned target skin and optional
    /// rigid body. Contact checks are independent expected measurements,
    /// never inferred from the just-produced pose. The original V1/V2 writer
    /// remains responsible for the final representation and rigid body checks.
    public static func encodeRetargeted(source: SkeletalClip, binding: SkinBinding,
                                       mapping: [SkeletalClip.RetargetJoint], body: SkeletalBody? = nil,
                                       contactChecks: [RetargetContactCheck] = [],
                                       additionalSampleTimes: [Double] = [],
                                       limits: Limits = .lab) throws -> Data {
        guard contactChecks.count <= 64,
              additionalSampleTimes.count <= min(limits.maximumKeyframes, Limits.lab.maximumKeyframes) else {
            throw RetargetRejection.incompatibleMappingOrBudget
        }
        guard additionalSampleTimes.allSatisfy({ (0...source.durationSeconds).contains($0) }) else {
            throw RetargetRejection.incompatibleMappingOrBudget
        }
        var times = Set(additionalSampleTimes)
        for (index, check) in contactChecks.enumerated() {
            guard body != nil, (0...source.durationSeconds).contains(check.timeSeconds),
                  check.targetMetres.x.isFinite, check.targetMetres.y.isFinite, check.targetMetres.z.isFinite,
                  check.maximumDistanceMetres.isFinite, check.maximumDistanceMetres >= 0 else {
                throw RetargetRejection.invalidContact(index: index)
            }
            switch (check.targetAxis, check.maximumAxisAngleRadians) {
            case (nil, nil): break
            case let (.some(axis), .some(tolerance)):
                let direction = SIMD3<Double>(axis)
                guard axis.x.isFinite, axis.y.isFinite, axis.z.isFinite,
                      abs(simd_length_squared(direction) - 1) <= 1e-5,
                      tolerance.isFinite, (0...Double.pi).contains(tolerance) else {
                    throw RetargetRejection.invalidContact(index: index)
                }
            default:
                throw RetargetRejection.invalidContact(index: index)
            }
            times.insert(check.timeSeconds)
        }
        let maxJoints = min(limits.maximumJoints, Limits.lab.maximumJoints)
        let maxKeys = min(limits.maximumKeyframes, Limits.lab.maximumKeyframes)
        guard let retargeted = source.retargeted(to: binding.skeleton, mapping: mapping,
                                                 additionalSampleTimes: times.sorted(), maximumJoints: maxJoints,
                                                 maximumSourceKeyframes: maxKeys,
                                                 maximumOutputKeyframes: maxKeys) else {
            throw RetargetRejection.incompatibleMappingOrBudget
        }
        let bytes: Data
        if let body {
            try validateRetargetContacts(retargeted, body: body, checks: contactChecks)
            bytes = try encode(binding: binding, clip: retargeted, body: body, limits: limits)
            // Check the actual stored values as well as the pre-encode pose.
            let restored = try decode(bytes, limits: limits)
            guard let restoredBody = restored.body else { throw Rejection.invalidRig }
            try validateRetargetContacts(restored.clip, body: restoredBody, checks: contactChecks)
        } else {
            bytes = try encode(binding: binding, clip: retargeted, limits: limits)
        }
        return bytes
    }

    private static func validateRetargetContacts(_ clip: SkeletalClip, body: SkeletalBody,
                                                 checks: [RetargetContactCheck]) throws {
        guard clip.matches(body.skeleton) else { throw Rejection.invalidRig }
        for (index, check) in checks.enumerated() {
            guard let pose = clip.sample(at: check.timeSeconds),
                  let frame = body.sample(pose)?.landmarks[check.landmarkID] else {
                throw RetargetRejection.invalidContact(index: index)
            }
            let error = simd_distance(SIMD3<Double>(frame.point), SIMD3<Double>(check.targetMetres))
            guard error <= check.maximumDistanceMetres else { throw RetargetRejection.missedContact(index: index) }
            if let axis = check.targetAxis, let tolerance = check.maximumAxisAngleRadians {
                let actual = SIMD3<Double>(frame.axis), expected = SIMD3<Double>(axis)
                // Directed angle, stable near parallel and antiparallel.
                let angle = atan2(simd_length(simd_cross(actual, expected)), simd_dot(actual, expected))
                guard angle.isFinite, angle <= tolerance else {
                    throw RetargetRejection.missedContact(index: index)
                }
            }
        }
    }
}
