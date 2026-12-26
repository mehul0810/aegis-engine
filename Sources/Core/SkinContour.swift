import simd

/// Compact bind-space sculpt controls. Centres, falloff radii and offsets
/// are caller measurements in metres. A control can be reused across split
/// meshes to avoid moving each side of a UV or material seam independently.
public struct SkinContour: Sendable {
    public struct Control: Sendable {
        let center, inverse, offset: SIMD3<Float>

        public init?(center: SIMD3<Float>, radii: SIMD3<Float>, offset: SIMD3<Float>) {
            guard (0..<3).allSatisfy({ (-10...10).contains(center[$0]) && (0.001...2).contains(radii[$0]) }),
                  simd_length(offset) <= 0.05, simd_length(offset / radii) <= 0.5 else { return nil }
            self.center = center
            inverse = 1 / radii
            self.offset = offset
        }
    }

    private let controls: [Control]

    public init?(controls: [Control]) {
        guard (1...32).contains(controls.count) else { return nil }
        self.controls = controls
    }

    /// Transform the normal by the inverse transpose of the same local
    /// differential as the point. Reject overlapping controls that fold the
    /// surface over. Validate final triangle areas when building the mesh.
    public func apply(_ vertex: SceneMesh.Vertex, strength: Float = 1) -> SceneMesh.Vertex? {
        guard (0...1).contains(strength), vertex.tangent == nil,
              (0..<3).allSatisfy({ (-10...10).contains(vertex.position[$0]) }),
              (0.98...1.02).contains(simd_length_squared(vertex.normal)) else { return nil }
        if strength == 0 { return vertex }
        var p = vertex.position
        var jacobian = matrix_identity_float3x3
        var active = false
        for control in controls {
            let d = (vertex.position - control.center) * control.inverse
            let t = 1 - simd_dot(d,d)
            if t <= 0 { continue }
            active = true
            let gradient = d * control.inverse * (-6 * t*t * strength)
            p += control.offset * (t*t*t * strength)
            for c in 0..<3 { jacobian[c] += control.offset * gradient[c] }
        }
        if !active { return vertex }
        guard simd_determinant(jacobian) > 0.12 else { return nil }
        let n = simd_normalize(jacobian.inverse.transpose * vertex.normal)
        guard (0.98...1.02).contains(simd_length_squared(n)) else { return nil }
        return .init(position: p, normal: n, uv: vertex.uv)
    }
}
