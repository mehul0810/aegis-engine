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

    /// Matrices in skeleton space. A pose belongs to its game-assigned skeleton identity.
    public func globalMatrices(for pose: Pose) -> [simd_float4x4]? {
        guard pose.skeletonID == id, pose.locals.count == joints.count else { return nil }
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
