import AegisCore
import Foundation

/// Local direct-light approximation on a convex patch with constant albedo.
/// The caller supplies a curvature radius and per-channel Gaussian lengths
/// in the same units. The table is built once, independently of camera pose.
package struct SkinDiffuseProfile: Sendable {
    package let material: SceneMesh.MaterialHandle
    package let samples: [SIMD4<Float>]

    package init?(material: SceneMesh.MaterialHandle, radius: Double, lengths: SIMD3<Double>) {
        guard radius.isFinite, radius > 0 else { return nil }
        let sigma = lengths / radius
        for c in 0..<3 where !sigma[c].isFinite || !(0.005...0.125).contains(sigma[c]) { return nil }
        self.material = material
        // Signed-square cosine coordinates resolve the light terminator
        // without requiring a large table. See skin_irradiance in Street.metal.
        var rows = [SIMD4<Float>](repeating: .zero, count: 129)
        for c in 0..<3 {
            // Equal-probability annuli of an isotropic 2D Gaussian. Map
            // tangent distance onto the sphere by the corresponding arc.
            let rings = (0..<64).map { i -> (Double, Double) in
                let q = (Double(i) + 0.5) / 64
                let angle = sigma[c] * sqrt(-2 * log(1 - q))
                return (cos(angle), sin(angle))
            }
            for i in rows.indices {
                let u = Double(i - 64) / 64
                let cosine = u * abs(u)
                let tangent = sqrt(max(0, 1 - cosine*cosine))
                var sum = 0.0
                for (z, r) in rings {
                    // Azimuthal mean of max(0, a + b cos(phi)).
                    let a = cosine * z, b = tangent * r
                    if a >= b { sum += a }
                    else if a > -b {
                        let phi = acos(max(-1, min(1, -a / b)))
                        sum += (a * phi + b * sin(phi)) / .pi
                    }
                }
                rows[i][c] = Float(sum / Double(rings.count))
            }
        }
        samples = rows
    }
}
