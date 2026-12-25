import Foundation
import simd

/// MikkTSpace-style orthogonalized tangent generator producing unit tangent XYZ
/// and bitangent handedness `W = ±1` from indexed `(position, normal, uv)` triangles.
public enum TangentSpaceBuilder {
    /// Generates one `SIMD4<Float>` tangent per vertex with guaranteed unit-length
    /// finite output (falls back cleanly to an orthonormal basis on degenerate UVs).
    public static func generate(positions: [SIMD3<Float>],
                                normals: [SIMD3<Float>],
                                uvs: [SIMD2<Float>],
                                indices: [UInt32]) -> [SIMD4<Float>]? {
        let count = positions.count
        guard count > 0, normals.count == count, uvs.count == count,
              !indices.isEmpty, indices.count.isMultiple(of: 3) else { return nil }
        let limit = UInt32(count)
        guard indices.allSatisfy({ $0 < limit }) else { return nil }

        var tan1 = Array(repeating: SIMD3<Float>.zero, count: count)
        var tan2 = Array(repeating: SIMD3<Float>.zero, count: count)

        for tri in stride(from: 0, to: indices.count, by: 3) {
            let i0 = Int(indices[tri])
            let i1 = Int(indices[tri + 1])
            let i2 = Int(indices[tri + 2])
            let e1 = positions[i1] - positions[i0]
            let e2 = positions[i2] - positions[i0]
            let d1 = uvs[i1] - uvs[i0]
            let d2 = uvs[i2] - uvs[i0]
            let det = d1.x * d2.y - d2.x * d1.y
            guard det.isFinite, abs(det) > 1e-8 else { continue }
            let inv = 1.0 / det
            let sdir = (e1 * d2.y - e2 * d1.y) * inv
            let tdir = (e2 * d1.x - e1 * d2.x) * inv
            tan1[i0] += sdir; tan1[i1] += sdir; tan1[i2] += sdir
            tan2[i0] += tdir; tan2[i1] += tdir; tan2[i2] += tdir
        }

        var result: [SIMD4<Float>] = []
        result.reserveCapacity(count)
        for i in 0..<count {
            let n = simd_length_squared(normals[i]) > 1e-8 ? simd_normalize(normals[i]) : SIMD3<Float>(0, 1, 0)
            let t = tan1[i]
            let ortho = t - n * simd_dot(n, t)
            if simd_length_squared(ortho) > 1e-8 {
                let unitT = simd_normalize(ortho)
                let handedness: Float = simd_dot(simd_cross(n, unitT), tan2[i]) < 0 ? -1 : 1
                result.append(SIMD4(unitT, handedness))
            } else {
                let axis = abs(n.y) > 0.99 ? SIMD3<Float>(1, 0, 0) : SIMD3<Float>(0, 1, 0)
                result.append(SIMD4(simd_normalize(simd_cross(axis, n)), 1))
            }
        }
        return result
    }
}
