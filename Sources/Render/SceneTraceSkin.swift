import AegisCore
import simd

extension SceneRenderMesh {
    /// CPU linear skinning for the serial scene trace. Supply a new mesh for
    /// each changed pose. Placements using this identifier share the pose.
    public init(identifier: SceneRenderIdentifier, skin: SkinBinding, pose: Skeleton.Pose) throws {
        guard skin.skeleton.joints.count <= 256 else { throw SceneSnapshotRendererError.invalidBudget }
        guard let palette = skin.palette(for: pose) else { throw SceneSnapshotRendererError.invalidPose }
        let source = skin.mesh
        let vertices = try zip(source.vertices, skin.influences).map { vertex, row in
            var blend = simd_float4x4(diagonal: .zero)
            for lane in 0..<4 {
                blend += palette[Int(row.jointIndices[lane])] * row.weights[lane]
            }
            let point = blend * SIMD4(vertex.position, 1)
            let linear = simd_float3x3(columns: (blend.columns.0.xyz, blend.columns.1.xyz, blend.columns.2.xyz))
            // Match deform_skin's inverse-transpose and tangent handedness,
            // but reject a collapsed basis before uploading any geometry.
            let determinant = simd_determinant(linear)
            guard determinant.isFinite, abs(determinant) > 1e-8 else {
                throw SceneSnapshotRendererError.invalidPose
            }
            let normal = simd_normalize(simd_transpose(simd_inverse(linear)) * vertex.normal)
            let tangent = vertex.tangent.map { t in
                let direction = linear * t.xyz
                let orthogonal = direction - normal * simd_dot(normal, direction)
                return SIMD4(simd_normalize(orthogonal), determinant < 0 ? -t.w : t.w)
            }
            return SceneMesh.Vertex(position: point.xyz, normal: normal, uv: vertex.uv, tangent: tangent)
        }
        guard let mesh = SceneMesh(vertices: vertices, indices: source.indices,
                                   materials: source.materials, submeshes: source.submeshes)
        else { throw SceneSnapshotRendererError.invalidPose }
        self.init(identifier: identifier, mesh: mesh)
    }
}

private extension SIMD4 where Scalar == Float {
    var xyz: SIMD3<Float> { [x,y,z] }
}
