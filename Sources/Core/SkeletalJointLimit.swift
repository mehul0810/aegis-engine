import simd

extension SkeletalBody {
    /// Radians about a unit axis in the joint's local rest frame. The
    /// origin is the rest translation, expressed in parent coordinates.
    public struct JointLimit: Equatable, Sendable {
        public struct Coupling: Equatable, Sendable {
            public let parentRatio: Float
            public let toleranceRadians: Float

            /// Require |twist - parentRatio * parentTwist| <= tolerance.
            public init?(parentRatio: Float, toleranceRadians: Float) {
                guard parentRatio.isFinite, (0...Float.pi).contains(toleranceRadians) else { return nil }
                self.parentRatio = parentRatio
                self.toleranceRadians = toleranceRadians
            }
        }

        public let jointID: UInt32
        public let localAxis: SIMD3<Float>
        public let twistRadians: SIMD2<Float>
        public let maximumSwingRadians: Float
        public let coupling: Coupling?

        public init?(jointID: UInt32, localAxis: SIMD3<Float>, twistRadians: SIMD2<Float>,
                     maximumSwingRadians: Float, coupling: Coupling? = nil) {
            guard abs(simd_length_squared(localAxis) - 1) <= 1e-5,
                  (-Float.pi...0).contains(twistRadians.x), (0...Float.pi).contains(twistRadians.y),
                  (0...Float.pi).contains(maximumSwingRadians) else { return nil }
            self.jointID = jointID
            self.localAxis = localAxis
            self.twistRadians = twistRadians
            self.maximumSwingRadians = maximumSwingRadians
            self.coupling = coupling
        }
    }

    struct BoundLimit: Sendable {
        let index: Int
        let axis: SIMD3<Double>
        let limit: JointLimit
        let parentSlot: Int?
    }

    static func bind(_ limits: [JointLimit], to skeleton: Skeleton,
                     indices: [UInt32: Int]) -> [BoundLimit]? {
        if limits.isEmpty { return [] }
        var byIndex = [Int: JointLimit]()
        for limit in limits {
            guard let i = indices[limit.jointID], byIndex.updateValue(limit, forKey: i) == nil else { return nil }
        }
        // Skeleton construction guarantees parent-before-child order. No
        // independent coupling graph or recursive dependency walk is needed.
        var slots = [Int: Int]()
        var result = [BoundLimit]()
        for (i, joint) in skeleton.joints.enumerated() {
            guard let limit = byIndex[i] else { continue }
            let parent = joint.parentIndex.flatMap { slots[$0] }
            guard limit.coupling == nil || parent != nil else { return nil }
            slots[i] = result.count
            result.append(.init(index: i, axis: simd_normalize(SIMD3<Double>(limit.localAxis)),
                                limit: limit, parentSlot: parent))
        }
        return result
    }

    func accepts(_ limits: [BoundLimit], _ pose: Skeleton.Pose) -> Bool {
        if limits.isEmpty { return true }
        return withUnsafeTemporaryAllocation(of: Double.self, capacity: limits.count) { twists in
            for (slot, bound) in limits.enumerated() {
                let rest = skeleton.joints[bound.index].restLocal
                let local = pose.locals[bound.index]
                // Allow only rounding noise from interpolation of rigid offsets.
                guard simd_distance(SIMD3<Double>(local.translation), SIMD3<Double>(rest.translation)) <= 1e-6
                else { return false }
                let a = SIMD4<Double>(rest.rotationXYZW), b = SIMD4<Double>(local.rotationXYZW)
                let q = a == b || a == -b ? simd_quatd(real: 1, imag: .zero)
                    : simd_quatd(vector: a).conjugate * simd_quatd(vector: b)
                // Canonicalize q and -q. Signed twist is ambiguous at a half
                // turn, including the pure swing singularity.
                // A Float axis-angle half turn need not round to real == 0.
                guard abs(q.real) > Double(Float.ulpOfOne) else { return false }
                let projected = simd_dot(q.imag, bound.axis)
                let twist = 2 * atan2(q.real < 0 ? -projected : projected, abs(q.real))
                let swing = 2 * atan2(simd_length(simd_cross(q.imag, bound.axis)), hypot(projected,q.real))
                let range = bound.limit.twistRadians
                guard twist >= Double(range.x), twist <= Double(range.y),
                      swing <= Double(bound.limit.maximumSwingRadians) else { return false }
                if let coupling = bound.limit.coupling {
                    guard let parent = bound.parentSlot, parent < slot,
                          abs(twist - Double(coupling.parentRatio) * twists[parent]) <= Double(coupling.toleranceRadians)
                    else { return false }
                }
                twists[slot] = twist
            }
            return true
        }
    }
}
