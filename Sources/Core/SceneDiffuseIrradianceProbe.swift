import simd

/// One bounded L2 spherical-harmonic diffuse environment sample in the fixed
/// world basis (+Y up, +X longitude zero, +Z positive longitude). Coefficients
/// contain cosine-convolved linear irradiance divided by pi (E/pi). They do
/// not encode visibility; a game selects probes for connected regions.
public struct SceneDiffuseIrradianceProbe: Equatable, Sendable {
    public static let coefficientCount = 9
    public static let logicalCoefficientBytes = coefficientCount * MemoryLayout<SIMD4<Float>>.stride
    public static let maximumAbsoluteCoefficient: Float = 256

    /// Real-SH order is `[Y00, Y1-1, Y10, Y11, Y2-2, Y2-1, Y20, Y21, Y22]`
    /// for the documented +Y-up, +X-longitude-zero, +Z-positive basis. The
    /// fourth lane is reserved and must be zero for a stable Metal float4 layout.
    public let coefficients: [SIMD4<Float>]

    public init?(coefficients: [SIMD4<Float>]) {
        guard coefficients.count == Self.coefficientCount,
              coefficients.allSatisfy({ value in
                  value.x.isFinite && abs(value.x) <= Self.maximumAbsoluteCoefficient &&
                  value.y.isFinite && abs(value.y) <= Self.maximumAbsoluteCoefficient &&
                  value.z.isFinite && abs(value.z) <= Self.maximumAbsoluteCoefficient && value.w == 0
              }) else { return nil }
        self.coefficients = coefficients.withUnsafeBufferPointer { Array($0) }
    }

    /// Interpolates in linear coefficient space. Exact endpoints preserve the
    /// original coefficients; malformed weights fail without changing either input.
    public func interpolated(to other: Self, weight: Float) -> Self? {
        guard weight.isFinite, (0...1).contains(weight) else { return nil }
        if weight == 0 { return self }
        if weight == 1 { return other }
        return Self(coefficients: zip(coefficients, other.coefficients).map {
            $0 * (1 - weight) + $1 * weight
        })
    }

    /// Evaluates E/pi for a unit or nonzero normal. Negative finite-SH lobes
    /// are clamped to black, matching the generic Metal material shader.
    public func diffuseRadiance(normal: SIMD3<Float>) -> SIMD3<Float>? {
        guard normal.x.isFinite, normal.y.isFinite, normal.z.isFinite else { return nil }
        let lengthSquared = simd_length_squared(normal)
        guard lengthSquared.isFinite, lengthSquared > 1e-8 else { return nil }
        let n = normal / sqrt(lengthSquared)
        let x = n.x, y = n.y, z = n.z
        let basis: [Float] = [
            0.2820947918,
            0.4886025119 * y,
            0.4886025119 * z,
            0.4886025119 * x,
            1.0925484306 * x * y,
            1.0925484306 * y * z,
            0.3153915653 * (3 * z * z - 1),
            1.0925484306 * x * z,
            0.5462742153 * (x * x - y * y)
        ]
        var result = SIMD3<Float>.zero
        for index in coefficients.indices {
            result += SIMD3(coefficients[index].x, coefficients[index].y, coefficients[index].z) * basis[index]
        }
        return simd_max(result, .zero)
    }
}
