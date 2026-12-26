import simd

/// An immutable rig definition. A game chooses an identity for the ordered joint layout
/// and a joint budget appropriate to its consumer.
public struct Skeleton: Sendable {
    public struct Transform: Equatable, Sendable {
        public let translation: SIMD3<Float>
        public let rotationXYZW: SIMD4<Float>
        public let scale: SIMD3<Float>

        public init?(translation: SIMD3<Float> = .zero, rotationXYZW: SIMD4<Float> = [0, 0, 0, 1],
                     scale: SIMD3<Float> = [1, 1, 1]) {
            guard translation.indices.allSatisfy({ translation[$0].isFinite }),
                  scale.indices.allSatisfy({ scale[$0].isFinite && scale[$0] > 0 }),
                  rotationXYZW.indices.allSatisfy({ rotationXYZW[$0].isFinite }) else { return nil }
            let lengthSquared = simd_length_squared(rotationXYZW)
            guard (0.998...1.002).contains(lengthSquared) else { return nil }
            self.translation = translation
            self.rotationXYZW = rotationXYZW / sqrt(lengthSquared)
            self.scale = scale
        }

        // Playback checkpoints contain already-normalized transforms. Re-normalizing
        // them here would change their Float bits and can alter an interrupted fade.
        init?(checkpointTranslation translation: SIMD3<Float>, rotationXYZW: SIMD4<Float>, scale: SIMD3<Float>) {
            let lengthSquared = simd_length_squared(rotationXYZW)
            guard translation.indices.allSatisfy({ translation[$0].isFinite }),
                  scale.indices.allSatisfy({ scale[$0].isFinite && scale[$0] > 0 }),
                  rotationXYZW.indices.allSatisfy({ rotationXYZW[$0].isFinite }),
                  (0.999999...1.000001).contains(lengthSquared) else { return nil }
            self.translation = translation
            self.rotationXYZW = rotationXYZW
            self.scale = scale
        }

        /// Both keyframe sampling and pose transitions interpolate in local joint space.
        /// The caller supplies a finite weight in 0...1.
        func interpolated(to other: Transform, weight: Float) -> Transform? {
            let rotation = simd_slerp(simd_quatf(vector: rotationXYZW),
                                      simd_quatf(vector: other.rotationXYZW), weight)
            // Rotation-only keys and fades must preserve rigid offsets exactly.
            // Separately weighting even two identical offsets can move a joint by one ULP.
            let t = translation == other.translation
                ? translation : translation * (1 - weight) + other.translation * weight
            let s = scale * (1 - weight) + other.scale * weight
            if let value = Transform(translation: t, rotationXYZW: rotation.vector, scale: s) { return value }

            // Separately rounded products can lose a positive subnormal scale or overflow a
            // finite translation. Retry the convex sum before rounding to Float in those cases.
            func linear(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> SIMD3<Float> {
                let t = Double(weight)
                return SIMD3<Float>(SIMD3<Double>(a) * (1 - t) + SIMD3<Double>(b) * t)
            }
            return Transform(translation: linear(translation, other.translation), rotationXYZW: rotation.vector,
                             scale: linear(scale, other.scale))
        }

        /// Column vectors, right-handed rotation, local translation in metres, T * R * S.
        fileprivate var matrix: simd_float4x4 {
            let rotation = simd_float3x3(simd_quatf(vector: rotationXYZW))
            return simd_float4x4(columns: (
                SIMD4(rotation.columns.0 * scale.x, 0),
                SIMD4(rotation.columns.1 * scale.y, 0),
                SIMD4(rotation.columns.2 * scale.z, 0),
                SIMD4(translation, 1)
            ))
        }
    }

    public struct Joint: Equatable, Sendable {
        public let id: UInt32
        /// Joint indices refer to this ordered table. A parent precedes its children.
        public let parentIndex: Int?
        public let restLocal: Transform

        public init(id: UInt32, parentIndex: Int?, restLocal: Transform) {
            self.id = id
            self.parentIndex = parentIndex
            self.restLocal = restLocal
        }
    }

    public struct Pose: Sendable {
        public let skeletonID: UInt64
        public let locals: [Transform]

        fileprivate init(skeletonID: UInt64, locals: [Transform]) {
            self.skeletonID = skeletonID
            self.locals = locals
        }
    }

    public let id: UInt64
    public let joints: [Joint]
    public let inverseBindMatrices: [simd_float4x4]

    public init?(id: UInt64, joints: [Joint], maximumJoints: Int) {
        guard maximumJoints > 0, (1...maximumJoints).contains(joints.count) else { return nil }
        var ids = Set<UInt32>()
        for (index, joint) in joints.enumerated() {
            guard ids.insert(joint.id).inserted else { return nil }
            if let parent = joint.parentIndex {
                guard parent >= 0, parent < index else { return nil }
            }
        }
        guard let rest = Self.globals(joints: joints, locals: joints.map(\.restLocal)) else { return nil }
        var inverses: [simd_float4x4] = []
        inverses.reserveCapacity(rest.count)
        for matrix in rest {
            let determinant = simd_determinant(matrix)
            guard determinant.isFinite, determinant > 0 else { return nil }
            let inverse = simd_inverse(matrix)
            guard Self.finite(inverse) else { return nil }
            inverses.append(inverse)
        }
        self.id = id
        self.joints = joints
        inverseBindMatrices = inverses
    }

    public var restPose: Pose { Pose(skeletonID: id, locals: joints.map(\.restLocal)) }

    public func pose(localTransforms: [Transform]) -> Pose? {
        guard localTransforms.count == joints.count else { return nil }
        return Pose(skeletonID: id, locals: localTransforms)
    }

    /// Crossfades joint-local transforms between two poses on this ordered rig.
    /// Supply a finite weight in 0...1. The endpoints return the exact input poses.
    public func blendedPose(from source: Pose, to destination: Pose, weight: Float) -> Pose? {
        blend(source, destination, weight: weight, subtree: nil)
    }

    /// Overlay only the given joint and its descendants in local space.
    /// Unselected joints retain the source pose, even at full weight. To
    /// release an interrupted reach, fade a frozen arm over the live gait.
    public func blendedPose(from source: Pose, to destination: Pose, subtreeRoot: Int, weight: Float) -> Pose? {
        guard joints.indices.contains(subtreeRoot), (0...1).contains(weight),
              globalMatrices(for: source) != nil, globalMatrices(for: destination) != nil else { return nil }
        return blend(source, destination, weight: weight, subtree: subtreeRoot)
    }

    private func blend(_ source: Pose, _ destination: Pose, weight: Float, subtree: Int?) -> Pose? {
        guard (0...1).contains(weight), accepts(source), accepts(destination) else { return nil }
        if weight == 0 { return source }
        if weight == 1 && subtree == nil { return destination }

        var locals = [Transform]()
        locals.reserveCapacity(joints.count)
        var included = [Bool]()
        if subtree != nil { included.reserveCapacity(joints.count) }
        for index in joints.indices {
            let a = source.locals[index]
            let b = destination.locals[index]
            if let subtree {
                // Parent indices precede children but siblings can be interleaved.
                let selected = index == subtree || (joints[index].parentIndex.map { included[$0] } ?? false)
                included.append(selected)
                if !selected { locals.append(a); continue }
                // A live subtree can change quaternion sign at a locked joint.
                // Blending equivalent rotations may round it off the bind axis.
                // Keep the exact endpoint at weight one and leave the full-pose
                // sampler used for playback checkpoints unchanged.
                if weight < 1, a.rotationXYZW == -b.rotationXYZW,
                   a.translation == b.translation, a.scale == b.scale {
                    locals.append(a)
                    continue
                }
            }
            if weight == 1 {
                locals.append(b)
            } else if a == b {
                locals.append(a)
            } else {
                guard let local = a.interpolated(to: b, weight: weight) else { return nil }
                locals.append(local)
            }
        }
        if subtree != nil, Self.globals(joints: joints, locals: locals) == nil { return nil }
        return Pose(skeletonID: id, locals: locals)
    }

    private func accepts(_ pose: Pose) -> Bool {
        pose.skeletonID == id && pose.locals.count == joints.count
    }

    /// Matrices in skeleton space. A pose belongs to its game-assigned skeleton identity.
    public func globalMatrices(for pose: Pose) -> [simd_float4x4]? {
        guard accepts(pose) else { return nil }
        return Self.globals(joints: joints, locals: pose.locals)
    }

    /// Converts rest-space vertices to skeleton space, one matrix per joint.
    public func skinningMatrices(for pose: Pose) -> [simd_float4x4]? {
        guard let globals = globalMatrices(for: pose) else { return nil }
        var result: [simd_float4x4] = []
        result.reserveCapacity(globals.count)
        for index in globals.indices {
            let matrix = globals[index] * inverseBindMatrices[index]
            guard Self.finite(matrix) else { return nil }
            result.append(matrix)
        }
        return result
    }

    private static func globals(joints: [Joint], locals: [Transform]) -> [simd_float4x4]? {
        var result: [simd_float4x4] = []
        result.reserveCapacity(joints.count)
        for (index, joint) in joints.enumerated() {
            let local = locals[index].matrix
            let global = joint.parentIndex.map { result[$0] * local } ?? local
            guard finite(global) else { return nil }
            result.append(global)
        }
        return result
    }

    private static func finite(_ matrix: simd_float4x4) -> Bool {
        for column in 0..<4 {
            for row in 0..<4 where !matrix[column][row].isFinite { return false }
        }
        return true
    }
}
