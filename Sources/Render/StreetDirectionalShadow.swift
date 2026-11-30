import AegisCore
import simd

/// A bounded directional light map with optional nested, texel-snapped coverage.
public struct StreetDirectionalShadow: Equatable, Sendable {
    /// `.filtered` is a bounded, contact-aware reference; `.hard` preserves the original path.
    public enum Filtering: Equatable, Sendable { case hard, filtered }
    public enum Anchor: Equatable, Sendable { case fixed, viewTarget }
    public static let resolution = 512
    /// Logical depth32Float storage; driver alignment and other resources are additional.
    public static let logicalTextureBytes = resolution * resolution * 4
    public let center: SIMD3<Float>
    public let radius: Float
    public let biasMeters: Float
    public let filtering: Filtering
    public let anchor: Anchor
    public let farRadius: Float?

    public var allocatedLogicalTextureBytes: Int {
        Self.logicalTextureBytes * (farRadius == nil ? 1 : 2)
    }

    /// The light-space square covers ±radius around the anchor. The light-axis depth range is fixed around center.
    /// Points outside the volume remain unshadowed.
    /// Bias is along the light direction in world meters and does not move geometry.
    /// The default scales with the fixed map's texel size; no single bias eliminates every artifact.
    /// Filtering is off by default and does not change the projection or receiver bias.
    /// A far radius adds a second map and requires the view-target anchor.
    public init?(center: SIMD3<Float>, radius: Float, biasMeters: Float? = nil, filtering: Filtering = .hard,
                 anchor: Anchor = .fixed, farRadius: Float? = nil) {
        let bias = biasMeters ?? radius * 0.0125
        guard (-1024...1024).contains(center.x), (-1024...1024).contains(center.y),
              (-1024...1024).contains(center.z), (4...32).contains(radius),
              (0...0.5).contains(bias) else { return nil }
        if let farRadius, anchor != .viewTarget || !(2 * radius...64).contains(farRadius) { return nil }
        self.center = center
        self.radius = radius
        self.biasMeters = bias
        self.filtering = filtering
        self.anchor = anchor
        self.farRadius = farRadius
    }

    // Match the existing fixed sun vector. Z is Metal's 0...1 orthographic depth.
    static let sun = simd_normalize(SIMD3<Float>(-0.64, 0.74, 0.33))
    static let lightRight = simd_normalize(simd_cross(SIMD3<Float>(0, 1, 0), sun))
    private static let lightUp = simd_cross(sun, lightRight)
    var lightViewProjection: simd_float4x4 {
        fixedProjection(radius: radius)
    }

    private func fixedProjection(radius: Float) -> simd_float4x4 {
        let eye = center + Self.sun * (2 * radius)
        return lightProjection(translation: [-simd_dot(Self.lightRight, eye), -simd_dot(Self.lightUp, eye),
                                             -simd_dot(Self.sun, eye)], radius: radius)
    }

    func lightViewProjection(following target: SIMD3<Float>) -> simd_float4x4 {
        projection(following: target, radius: radius)
    }

    func farLightViewProjection(following target: SIMD3<Float>) -> simd_float4x4? {
        farRadius.map { projection(following: target, radius: $0) }
    }

    private func projection(following target: SIMD3<Float>, radius: Float) -> simd_float4x4 {
        guard anchor == .viewTarget, target.indices.allSatisfy({ (-2048...2048).contains(target[$0]) }) else {
            return fixedProjection(radius: radius)
        }
        let x = Self.lightRight
        let y = Self.lightUp
        let z = Self.sun
        let texel = 2 * radius / Float(Self.resolution)
        let snappedX = (simd_dot(x, target) / texel).rounded() * texel
        let snappedY = (simd_dot(y, target) / texel).rounded() * texel
        // Keep the light-axis range fixed so the compare bias retains meter units.
        let eye = center + z * (2 * radius)
        return lightProjection(translation: [-snappedX, -snappedY, -simd_dot(z, eye)], radius: radius)
    }

    private func lightProjection(translation: SIMD3<Float>, radius: Float) -> simd_float4x4 {
        let x = Self.lightRight
        let y = Self.lightUp
        let z = Self.sun
        let view = simd_float4x4(columns: ([x.x, y.x, z.x, 0], [x.y, y.y, z.y, 0], [x.z, y.z, z.z, 0],
                                           SIMD4(translation, 1)))
        let projection = simd_float4x4(columns: ([1 / radius, 0, 0, 0], [0, 1 / radius, 0, 0],
                                                 [0, 0, -1 / (4 * radius), 0], [0, 0, 0, 1]))
        return projection * view
    }

    var depthBias: Float { biasMeters / (4 * radius) }

    // Bound the existing street draw list before enabling a second geometry pass.
    static func supports(_ layout: StreetLayout) -> Bool {
        StreetGeometryBudget.supports(layout)
    }
}
