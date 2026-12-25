import AegisCore
import simd

/// A bounded directional light map with optional nested, texel-snapped coverage.
public struct StreetDirectionalShadow: Equatable, Sendable {
    /// `.filtered` is a bounded, contact-aware reference; `.hard` preserves the original path.
    public enum Filtering: Equatable, Sendable { case hard, filtered }
    public enum Anchor: Equatable, Sendable {
        case fixed, viewTarget
        case cameraDepth(DepthSlices)
    }

    public struct DepthSlices: Equatable, Sendable {
        public let splitMeters: Float
        public let farMeters: Float

        public init?(splitMeters: Float, farMeters: Float) {
            guard (2...32).contains(splitMeters), (splitMeters + 4...120).contains(farMeters) else { return nil }
            self.splitMeters = splitMeters
            self.farMeters = farMeters
        }

        var blendMeters: Float { min(2, splitMeters * 0.2) }
    }
    public static let resolution = 512
    public static let supportedResolutions: Set<Int> = [512, 1024, 2048, 4096]
    /// Logical depth32Float storage for the default 512² map; driver alignment and other resources are additional.
    public static let logicalTextureBytes = resolution * resolution * 4
    public let mapResolution: Int
    public let center: SIMD3<Float>
    public let radius: Float
    public let biasMeters: Float
    public let filtering: Filtering
    public let anchor: Anchor
    public let farRadius: Float?
    public let cullStaticCasters: Bool

    public var allocatedLogicalTextureBytes: Int {
        mapResolution * mapResolution * 4 * mapCount
    }

    var mapCount: Int {
        if case .cameraDepth = anchor { return 2 }
        return farRadius == nil ? 1 : 2
    }

    /// The light-space square covers ±radius around the anchor. The light-axis depth range is fixed around center.
    /// Points outside the volume remain unshadowed.
    /// Bias is along the light direction in world meters and does not move geometry.
    /// The default scales with the fixed map's texel size; no single bias eliminates every artifact.
    /// Filtering is off by default and does not change the projection or receiver bias.
    /// A far radius adds a second nested map and requires the view-target anchor.
    /// The camera-depth anchor fits both maps from its slice settings and the active view.
    public init?(center: SIMD3<Float>, radius: Float, biasMeters: Float? = nil, filtering: Filtering = .hard,
                 anchor: Anchor = .fixed, farRadius: Float? = nil, cullStaticCasters: Bool = false,
                 resolution: Int = StreetDirectionalShadow.resolution) {
        let bias = biasMeters ?? radius * 0.0125
        guard Self.supportedResolutions.contains(resolution),
              (-1024...1024).contains(center.x), (-1024...1024).contains(center.y),
              (-1024...1024).contains(center.z), (4...32).contains(radius),
              (0...0.5).contains(bias) else { return nil }
        if let farRadius, anchor != .viewTarget || !(2 * radius...64).contains(farRadius) { return nil }
        self.mapResolution = resolution
        self.center = center
        self.radius = radius
        self.biasMeters = bias
        self.filtering = filtering
        self.anchor = anchor
        self.farRadius = farRadius
        self.cullStaticCasters = cullStaticCasters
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
        let texel = 2 * radius / Float(mapResolution)
        let snappedX = (simd_dot(x, target) / texel).rounded() * texel
        let snappedY = (simd_dot(y, target) / texel).rounded() * texel
        // Keep the light-axis range fixed so the compare bias retains meter units.
        let eye = center + z * (2 * radius)
        return lightProjection(translation: [-snappedX, -snappedY, -simd_dot(z, eye)], radius: radius)
    }

    struct DepthFrame {
        let near: simd_float4x4
        let far: simd_float4x4
        let inverseDepthRanges: SIMD2<Float>
        let depthPlane: SIMD4<Float>
        let selection: SIMD4<Float>
    }

    func depthFrame(eye: SIMD3<Float>, view: simd_float4x4, nearPlane: Float,
                    projectionScale: SIMD2<Float>) -> DepthFrame? {
        guard case let .cameraDepth(slices) = anchor else { return nil }
        let forward = -SIMD3(view[0].z, view[1].z, view[2].z)
        guard abs(simd_length_squared(forward) - 1) < 0.001,
              eye.indices.allSatisfy({ eye[$0].isFinite }),
              projectionScale.x.isFinite, projectionScale.x > 0,
              projectionScale.y.isFinite, projectionScale.y > 0 else { return nil }
        let blendStart = slices.splitMeters - slices.blendMeters
        let blendEnd = slices.splitMeters + slices.blendMeters
        guard nearPlane > 0, nearPlane < blendStart else { return nil }
        let cornerSlope = simd_length(1 / projectionScale)
        guard cornerSlope.isFinite, cornerSlope <= 9 else { return nil }

        func layer(_ start: Float, _ end: Float) -> (simd_float4x4, Float) {
            let halfDepth = (end - start) * 0.5
            let corner = end * cornerSlope
            // The enclosure depends on projection and interval, so yaw and pitch cannot resize it.
            let sphere = sqrt(halfDepth * halfDepth + corner * corner)
            let radius = ceil(sphere * (1 + 4 / Float(mapResolution)) * 4) * 0.25
            let center = eye + forward * ((start + end) * 0.5)
            let texel = 2 * radius / Float(mapResolution)
            func snap(_ axis: SIMD3<Float>) -> Float { (simd_dot(axis, center) / texel).rounded() * texel }
            // Leave room toward the sun for off-camera casters outside the receiver slice.
            let casterPadding: Float = 24
            let depthRange = 2 * radius + casterPadding
            let lightEye = snap(Self.sun) + radius + casterPadding
            let shift = SIMD3(-snap(Self.lightRight), -snap(Self.lightUp), -lightEye)
            return (lightProjection(translation: shift, radius: radius, depthRange: depthRange), 1 / depthRange)
        }

        let near = layer(nearPlane, blendEnd)
        let far = layer(blendStart, slices.farMeters)
        return DepthFrame(near: near.0, far: far.0, inverseDepthRanges: [near.1, far.1],
                          depthPlane: SIMD4(forward, -simd_dot(forward, eye)),
                          selection: [blendStart, blendEnd, slices.farMeters - slices.blendMeters, slices.farMeters])
    }

    private func lightProjection(translation: SIMD3<Float>, radius: Float, depthRange: Float? = nil) -> simd_float4x4 {
        let x = Self.lightRight
        let y = Self.lightUp
        let z = Self.sun
        let view = simd_float4x4(columns: ([x.x, y.x, z.x, 0], [x.y, y.y, z.y, 0], [x.z, y.z, z.z, 0],
                                           SIMD4(translation, 1)))
        let projection = simd_float4x4(columns: ([1 / radius, 0, 0, 0], [0, 1 / radius, 0, 0],
                                                 [0, 0, -1 / (depthRange ?? (4 * radius)), 0], [0, 0, 0, 1]))
        return projection * view
    }

    var depthBias: Float { biasMeters / (4 * radius) }

    // Bound the existing street draw list before enabling a second geometry pass.
    static func supports(_ layout: StreetLayout) -> Bool {
        StreetGeometryBudget.supports(layout)
    }
}
