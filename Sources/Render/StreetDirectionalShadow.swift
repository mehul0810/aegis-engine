import AegisCore
import simd

/// One fixed, world-space directional shadow reference. This is not a cascade or a world shadow system.
public struct StreetDirectionalShadow: Equatable, Sendable {
    /// `.filtered` is a bounded, contact-aware reference; `.hard` preserves the original path.
    public enum Filtering: Equatable, Sendable { case hard, filtered }
    public static let resolution = 512
    /// Logical depth32Float storage; driver alignment and other resources are additional.
    public static let logicalTextureBytes = resolution * resolution * 4
    public let center: SIMD3<Float>
    public let radius: Float
    public let biasMeters: Float
    public let filtering: Filtering

    /// The light-space square covers ±radius around center. Points outside the fixed volume remain unshadowed.
    /// Bias is along the light direction in world meters and does not move geometry.
    /// The default scales with the fixed map's texel size; no single bias eliminates every artifact.
    /// Filtering is off by default and does not change the projection or receiver bias.
    public init?(center: SIMD3<Float>, radius: Float, biasMeters: Float? = nil, filtering: Filtering = .hard) {
        let bias = biasMeters ?? radius * 0.0125
        guard (-1024...1024).contains(center.x), (-1024...1024).contains(center.y),
              (-1024...1024).contains(center.z), (4...32).contains(radius),
              (0...0.5).contains(bias) else { return nil }
        self.center = center
        self.radius = radius
        self.biasMeters = bias
        self.filtering = filtering
    }

    // Match the existing fixed sun vector. Z is Metal's 0...1 orthographic depth.
    static let sun = simd_normalize(SIMD3<Float>(-0.64, 0.74, 0.33))
    var lightViewProjection: simd_float4x4 {
        let eye = center + Self.sun * (2 * radius)
        let z = Self.sun
        let x = simd_normalize(simd_cross(SIMD3<Float>(0, 1, 0), z))
        let y = simd_cross(z, x)
        let view = simd_float4x4(columns: ([x.x, y.x, z.x, 0], [x.y, y.y, z.y, 0],
                                           [x.z, y.z, z.z, 0],
                                           [-simd_dot(x, eye), -simd_dot(y, eye), -simd_dot(z, eye), 1]))
        let orthographic = simd_float4x4(columns: ([1 / radius, 0, 0, 0], [0, 1 / radius, 0, 0],
                                                   [0, 0, -1 / (4 * radius), 0], [0, 0, 0, 1]))
        return orthographic * view
    }
    var depthBias: Float { biasMeters / (4 * radius) }

    // Bound the existing street draw list before enabling a second geometry pass.
    static func supports(_ layout: StreetLayout) -> Bool {
        func valid(_ p: SIMD2<Float>) -> Bool {
            (-1024...1024).contains(p.x) && (-1024...1024).contains(p.y)
        }
        let bounds = layout.footprint
        let extent = bounds.upper - bounds.lower
        return layout.buildings.count <= 64 && layout.interiors.count <= 8
            && valid(bounds.lower) && valid(bounds.upper)
            && (1...256).contains(extent.x) && (1...256).contains(extent.y)
            && layout.buildings.allSatisfy { valid($0.lower) && valid($0.upper) }
            && valid(layout.playerStart) && valid(layout.carStart) && valid(layout.goal)
    }
}
