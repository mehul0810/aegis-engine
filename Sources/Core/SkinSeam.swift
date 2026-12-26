import simd

extension SkinBinding {
    /// Join a split garment, cuff or other authored seam in the neutral pose.
    /// Keys are vertex indices on this part, values are indices on the
    /// reference part. Include each UV split explicitly. Matching positions
    /// alone would reopen the seam under motion, so also match skin weights.
    /// Keep independent shading and reject a fold or degenerate triangle.
    public func stitched(to reference: SkinBinding, vertices pairs: [Int: Int],
                         maximumGapMetres: Float,
                         trianglePolicy: SceneMesh.TrianglePolicy = .standard) -> SkinBinding? {
        guard (1...1024).contains(pairs.count), (0...0.025).contains(maximumGapMetres),
              skeleton.id == reference.skeleton.id, skeleton.joints == reference.skeleton.joints
        else { return nil }
        var points = mesh.vertices
        var weights = influences
        for (local, anchor) in pairs {
            guard points.indices.contains(local), reference.mesh.vertices.indices.contains(anchor)
            else { return nil }
            let old = points[local]
            let position = reference.mesh.vertices[anchor].position
            guard simd_distance(old.position, position) <= maximumGapMetres else { return nil }
            points[local] = .init(position: position, normal: old.normal, uv: old.uv, tangent: old.tangent)
            weights[local] = reference.influences[anchor]
        }
        guard mesh.preservesWinding(points),
              let joined = SceneMesh(vertices: points, indices: mesh.indices, materials: mesh.materials,
                                     submeshes: mesh.submeshes, trianglePolicy: trianglePolicy)
        else { return nil }
        return SkinBinding(skeleton: skeleton, mesh: joined, influences: weights)
    }
}

extension SceneMesh {
    /// Small bind-space corrections must preserve the orientation of
    /// each triangle. A positive differential at its corners alone does
    /// not exclude a fold between them.
    package func preservesWinding(_ proposed: [Vertex], relativeTo original: [Vertex]? = nil,
                                  minimumAreaFraction: Double = 0) -> Bool {
        let reference = original ?? vertices
        guard (0...1).contains(minimumAreaFraction), proposed.count == vertices.count,
              reference.count == vertices.count else { return false }
        for i in stride(from: 0, to: indices.count, by: 3) {
            let a = Int(indices[i]), b = Int(indices[i+1]), c = Int(indices[i+2])
            // Match fine-detail admission. A Float cross can lose the sign
            // of the dot product for two nearly parallel edges.
            func area(_ v: [Vertex]) -> SIMD3<Double> {
                let origin = SIMD3<Double>(v[a].position)
                return simd_cross(SIMD3<Double>(v[b].position)-origin, SIMD3<Double>(v[c].position)-origin)
            }
            let old = area(reference)
            guard simd_dot(old, area(proposed)) > minimumAreaFraction * simd_length_squared(old)
            else { return false }
        }
        return true
    }
}
