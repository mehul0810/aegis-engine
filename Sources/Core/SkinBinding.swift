import simd

/// Four influences per vertex over the owning skeleton's ordered joint table.
public struct SkinBinding: Sendable {
    public struct Influences: Equatable, Sendable {
        public let jointIndices: SIMD4<UInt16>
        public let weights: SIMD4<Float>

        public init?(jointIndices: SIMD4<UInt16>, weights: SIMD4<Float>) {
            guard weights.indices.allSatisfy({ (0...1).contains(weights[$0]) }) else { return nil }
            let sum = weights.x + weights.y + weights.z + weights.w
            guard (0.999...1.001).contains(sum) else { return nil }
            self.jointIndices = jointIndices
            self.weights = weights / sum
        }
    }

    public let skeleton: Skeleton
    public let mesh: SceneMesh
    public let influences: [Influences]

    public init?(skeleton: Skeleton, mesh: SceneMesh, influences: [Influences]) {
        guard influences.count == mesh.vertices.count,
              skeleton.joints.count <= Int(UInt16.max) + 1,
              influences.allSatisfy({ row in
                  row.jointIndices.indices.allSatisfy { Int(row.jointIndices[$0]) < skeleton.joints.count }
              }) else { return nil }
        self.skeleton = skeleton
        self.mesh = mesh
        self.influences = influences
    }

    public func palette(for pose: Skeleton.Pose) -> [simd_float4x4]? {
        skeleton.skinningMatrices(for: pose)
    }
}
