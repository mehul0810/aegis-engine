import simd

/// One preintegrated, opaque metal response for a planar normal and material.
/// All directions are world-space vectors pointing away from the receiver.
/// The caller supplies linear RGB after GGX integration including Fresnel.
/// Select the response for the current light field before building the view.
public struct SceneSpecularResponse: Equatable, Sendable {
    public static let side = 5
    public static let sampleCount = side * side
    package static let vectorCount = 5 + sampleCount
    public static let logicalCoefficientBytes = vectorCount * MemoryLayout<SIMD4<Float>>.stride

    // A single compact allocation also keeps the absent view cost to one reference.
    package let vectors: [SIMD4<Float>]

    /// Grid coordinates are (V·T, V·B) / (V·N), B = N × T. Order samples by
    /// increasing T within each row and increasing B across rows. The outer
    /// quarter of each half-extent fades back to the original environment.
    /// Supply perpendicular unit axes. The grid must stay in [-4, 4]².
    public init?(normal: SIMD3<Float>, tangent: SIMD3<Float>, baseColor: SIMD3<Float>,
                 roughness: Float, center: SIMD2<Float>, halfExtent: SIMD2<Float>,
                 radiance: [SIMD3<Float>]) {
        guard radiance.count == Self.sampleCount, (0.05...1).contains(roughness),
              abs(simd_length_squared(normal) - 1) <= 1e-5,
              abs(simd_length_squared(tangent) - 1) <= 1e-5,
              abs(simd_dot(normal, tangent)) <= 1e-5,
              (0..<2).allSatisfy({
                  (0.001...4).contains(halfExtent[$0]) && abs(center[$0]) + halfExtent[$0] <= 4
              }),
              (0..<3).allSatisfy({ (0...1).contains(baseColor[$0]) }),
              radiance.allSatisfy({ rgb in (0..<3).allSatisfy { (0...32).contains(rgb[$0]) } })
        else { return nil }
        let n = simd_normalize(normal)
        let b = simd_normalize(simd_cross(n, tangent))
        let t = simd_cross(b, n)
        var payload = [SIMD4<Float>]()
        payload.reserveCapacity(Self.vectorCount)
        payload.append(SIMD4(n, roughness))
        payload.append(SIMD4(t, 1 / halfExtent.x))
        payload.append(SIMD4(b, 1 / halfExtent.y))
        payload.append(SIMD4(baseColor, 0))
        payload.append([center.x, center.y, 0, 0])
        for rgb in radiance { payload.append(SIMD4(rgb, 0)) }
        vectors = payload
    }
}
