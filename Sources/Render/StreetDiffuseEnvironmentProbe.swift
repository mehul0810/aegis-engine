import AegisCore
import simd

/// A bounded equirectangular environment reduced to diffuse irradiance SH.
/// This stores no source image and supplies no specular reflection.
public struct StreetDiffuseEnvironmentProbe: Equatable, Sendable {
    public static let minimumWidth = 8
    public static let minimumHeight = 4
    public static let maximumWidth = 512
    public static let maximumHeight = 256
    public static let maximumRadiance: Float = 32
    public static let logicalUniformBytes = 9 * MemoryLayout<SIMD4<Float>>.stride

    /// Real SH basis coefficients contain normalized diffuse irradiance in linear RGB.
    /// The fixed environment convention is +Y up, +X longitude zero, and +Z positive longitude.
    let shaderCoefficients: [SIMD4<Float>]

    /// Renderer-neutral form for a generic scene view. It keeps the probe's
    /// established basis and bounded coefficients without transferring its source image.
    public var sceneDiffuseIrradiance: SceneDiffuseIrradianceProbe? {
        SceneDiffuseIrradianceProbe(coefficients: shaderCoefficients)
    }

    /// Builds an L2 cosine-convolved probe from row-major, linear RGB lat-long texels.
    /// Rows run from the north pole to the south pole. Pixel storage is bounded before integration.
    public init?(width: Int, height: Int, linearRGB: [SIMD3<Float>]) {
        guard (Self.minimumWidth...Self.maximumWidth).contains(width),
              (Self.minimumHeight...Self.maximumHeight).contains(height),
              linearRGB.count == width * height,
              linearRGB.allSatisfy({ Self.valid($0) }) else { return nil }

        let first = linearRGB[0]
        if linearRGB.allSatisfy({ $0 == first }) {
            shaderCoefficients = [SIMD4<Float>(first * Float.pi.squareRoot() * 2, 0),
                                  .zero, .zero, .zero, .zero, .zero, .zero, .zero, .zero]
            return
        }

        let longitudeStep = 2 * Double.pi / Double(width)
        var radianceCoefficients = [SIMD3<Double>](repeating: .zero, count: 9)
        for y in 0..<height {
            let theta0 = Double.pi * Double(y) / Double(height)
            let theta1 = Double.pi * Double(y + 1) / Double(height)
            let theta = (theta0 + theta1) * 0.5
            let sinTheta = sin(theta)
            let ringSolidAngle = longitudeStep * (cos(theta0) - cos(theta1))
            for x in 0..<width {
                let longitude = 2 * Double.pi * (Double(x) + 0.5) / Double(width) - Double.pi
                let direction = SIMD3<Double>(sinTheta * cos(longitude), cos(theta), sinTheta * sin(longitude))
                let basis = Self.basis(direction)
                let pixel = linearRGB[y * width + x]
                let radiance = SIMD3<Double>(Double(pixel.x), Double(pixel.y), Double(pixel.z))
                radianceCoefficients[0] += radiance * (basis.0 * ringSolidAngle)
                radianceCoefficients[1] += radiance * (basis.1 * ringSolidAngle)
                radianceCoefficients[2] += radiance * (basis.2 * ringSolidAngle)
                radianceCoefficients[3] += radiance * (basis.3 * ringSolidAngle)
                radianceCoefficients[4] += radiance * (basis.4 * ringSolidAngle)
                radianceCoefficients[5] += radiance * (basis.5 * ringSolidAngle)
                radianceCoefficients[6] += radiance * (basis.6 * ringSolidAngle)
                radianceCoefficients[7] += radiance * (basis.7 * ringSolidAngle)
                radianceCoefficients[8] += radiance * (basis.8 * ringSolidAngle)
            }
        }

        let cosineKernel: [Double] = [1, 2.0 / 3, 2.0 / 3, 2.0 / 3,
                                      1.0 / 4, 1.0 / 4, 1.0 / 4, 1.0 / 4, 1.0 / 4]
        shaderCoefficients = radianceCoefficients.indices.map { index in
            let c = radianceCoefficients[index] * cosineKernel[index]
            return SIMD4<Float>(SIMD3<Float>(Float(c.x), Float(c.y), Float(c.z)), 0)
        }
    }

    private init(shaderCoefficients: [SIMD4<Float>]) {
        self.shaderCoefficients = shaderCoefficients
    }

    /// Mixes two environments in linear SH space before the shader's nonnegative clamp.
    /// The endpoint probes are preserved exactly.
    public func interpolated(to other: Self, weight: Float) -> Self? {
        guard (0...1).contains(weight) else { return nil }
        if weight == 0 { return self }
        if weight == 1 { return other }
        return Self(shaderCoefficients: zip(shaderCoefficients, other.shaderCoefficients).map {
            $0 * (1 - weight) + $1 * weight
        })
    }

    /// Rotates incoming environment lighting around world Y without resampling
    /// the source image. Positive radians turn +X toward +Z. The nine L2 SH
    /// coefficients are transformed directly, including the quadratic terms.
    public func rotatedAroundY(radians: Float) -> Self? {
        guard radians.isFinite, abs(radians) <= 100_000 else { return nil }
        if radians == 0 { return self }
        let c = cos(radians), s = sin(radians)
        let old = shaderCoefficients
        var value = old
        value[3] = c * old[3] - s * old[2]
        value[2] = s * old[3] + c * old[2]
        value[4] = c * old[4] - s * old[5]
        value[5] = s * old[4] + c * old[5]
        let a = -0.31539156525252005 * old[6] + 0.5462742152960396 * old[8]
        let b = 0.5462742152960396 * old[7]
        let d = 0.6307831305050401 * old[6]
        let yy = -0.31539156525252005 * old[6] - 0.5462742152960396 * old[8]
        let xxNew = c*c*a + s*s*d - 2*c*s*b
        let zzNew = s*s*a + c*c*d + 2*c*s*b
        let xzNew = c*s*(a-d) + (c*c-s*s)*b
        value[6] = zzNew / 0.6307831305050401
        value[8] = (xxNew - yy) / 1.0925484305920792
        value[7] = xzNew / 0.5462742152960396
        return Self(shaderCoefficients: value)
    }

    /// Evaluates the normalized diffuse response, E/π, for a world-space surface normal.
    /// High-frequency negative lobes from the finite SH projection are clamped to black.
    public func diffuseRadiance(normal: SIMD3<Float>) -> SIMD3<Float>? {
        guard normal.x.isFinite, normal.y.isFinite, normal.z.isFinite else { return nil }
        let lengthSquared = simd_length_squared(normal)
        guard lengthSquared.isFinite, lengthSquared > 1e-8 else { return nil }
        let unitFloat = normal / sqrt(lengthSquared)
        let unit = SIMD3<Double>(Double(unitFloat.x), Double(unitFloat.y), Double(unitFloat.z))
        let b = Self.basis(unit)
        let weights: [Double] = [b.0, b.1, b.2, b.3, b.4, b.5, b.6, b.7, b.8]
        var result = SIMD3<Float>.zero
        for index in shaderCoefficients.indices {
            result += SIMD3(shaderCoefficients[index].x, shaderCoefficients[index].y,
                            shaderCoefficients[index].z) * Float(weights[index])
        }
        return simd_max(result, .zero)
    }

    private static func valid(_ color: SIMD3<Float>) -> Bool {
        color.x.isFinite && color.y.isFinite && color.z.isFinite
            && (0...maximumRadiance).contains(color.x)
            && (0...maximumRadiance).contains(color.y)
            && (0...maximumRadiance).contains(color.z)
    }

    private static func basis(_ d: SIMD3<Double>)
        -> (Double, Double, Double, Double, Double, Double, Double, Double, Double) {
        let x = d.x, y = d.y, z = d.z
        return (0.28209479177387814,
                0.4886025119029199 * y,
                0.4886025119029199 * z,
                0.4886025119029199 * x,
                1.0925484305920792 * x * y,
                1.0925484305920792 * y * z,
                0.31539156525252005 * (3 * z * z - 1),
                1.0925484305920792 * x * z,
                0.5462742152960396 * (x * x - y * y))
    }
}
