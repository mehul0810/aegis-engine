import simd

/// A spot emits along its world-space axis. Both cutoffs are cosines of half-angles.
public struct SceneSpotCone: Equatable, Sendable {
    public let direction: SIMD3<Float>
    public let innerCosine: Float
    public let outerCosine: Float

    public init?(direction: SIMD3<Float>, innerCosine: Float, outerCosine: Float) {
        let axis = SIMD3<Double>(direction)
        let length = simd_length(axis)
        guard length.isFinite, length > 0,
              outerCosine >= 0, outerCosine < innerCosine, innerCosine <= 1 else { return nil }
        self.direction = SIMD3<Float>(axis / length)
        self.innerCosine = innerCosine
        self.outerCosine = outerCosine
    }
}

/// Two-sided, world-aligned highlight shape for the wet film only.
/// Direct substrate lighting and CPU irradiance still use the point center.
public struct SceneLightPanel: Equatable, Sendable {
    public enum Plane: Sendable { case xy, xz }
    public let plane: Plane
    public let halfSizeMeters: SIMD2<Float>

    public init?(plane: Plane, halfSizeMeters: SIMD2<Float>) {
        guard (0.005...16).contains(halfSizeMeters.x),
              (0.005...16).contains(halfSizeMeters.y) else { return nil }
        self.plane = plane
        self.halfSizeMeters = halfSizeMeters
    }
}

/// One unshadowed emitter in absolute metres. A missing cone selects point emission.
public struct SceneLocalLight: Equatable, Sendable {
    public static let maximumRangeMeters: Float = 4_096
    public let identifier: SceneRenderIdentifier
    public let position: WorldPosition
    public let linearColor: SIMD3<Float>
    /// Peak relative linear intensity at the emitter.
    public let intensity: Float
    public let rangeMeters: Float
    public let visibilityMask: UInt64
    public let spotCone: SceneSpotCone?
    public let reflectionPanel: SceneLightPanel?

    public init?(identifier: SceneRenderIdentifier, position: WorldPosition, linearColor: SIMD3<Float>,
                 intensity: Float, rangeMeters: Float, visibilityMask: UInt64 = .max,
                 spotCone: SceneSpotCone? = nil) {
        self.init(identifier: identifier, position: position, linearColor: linearColor, intensity: intensity,
                  rangeMeters: rangeMeters, visibilityMask: visibilityMask, spotCone: spotCone, reflectionPanel: nil)
    }

    public init?(identifier: SceneRenderIdentifier, position: WorldPosition, linearColor: SIMD3<Float>,
                 intensity: Float, rangeMeters: Float, visibilityMask: UInt64 = .max,
                 spotCone: SceneSpotCone? = nil, reflectionPanel: SceneLightPanel?) {
        if let panel = reflectionPanel {
            guard spotCone == nil, simd_length(panel.halfSizeMeters) <= rangeMeters else { return nil }
        }
        guard (0...1).contains(linearColor.x), (0...1).contains(linearColor.y),
              (0...1).contains(linearColor.z),
              (0...SceneRenderDirectionalLight.maximumIntensity).contains(intensity),
              rangeMeters > 0, rangeMeters <= Self.maximumRangeMeters else { return nil }
        self.identifier = identifier
        self.position = position
        self.linearColor = linearColor
        self.intensity = intensity
        self.rangeMeters = rangeMeters
        self.visibilityMask = visibilityMask
        self.spotCone = spotCone
        self.reflectionPanel = reflectionPanel
    }
}

/// Immutable CPU reference input. IDs are unique within this set.
public struct SceneLocalLightSet: Sendable {
    public static let maximumSubmittedLights = 256
    public static let maximumLightsPerView = 32
    private let orderedLights: [SceneLocalLight]

    public init?(_ lights: [SceneLocalLight]) {
        guard lights.count <= Self.maximumSubmittedLights else { return nil }
        let ordered = lights.sorted { $0.identifier.rawValue < $1.identifier.rawValue }
        for (first, second) in zip(ordered, ordered.dropFirst()) where first.identifier == second.identifier {
            return nil
        }
        orderedLights = ordered
    }

    /// Returns all layer-matching emitters in ID order. An invalid budget, excess match,
    /// or matching centre outside the view's local coordinate budget rejects the whole selection.
    public func selected(in view: SceneRenderView, maximumLights: Int) -> [SceneViewLocalLight]? {
        guard (0...Self.maximumLightsPerView).contains(maximumLights) else { return nil }
        var result: [SceneViewLocalLight] = []
        for light in orderedLights where light.visibilityMask & view.visibilityMask != 0 {
            guard result.count < maximumLights,
                  let local = light.position.relative(to: view.worldOrigin,
                      maximumAxisOffsetMeters: view.maximumAxisOffsetMeters) else { return nil }
            result.append(SceneViewLocalLight(light: light, localPosition: local))
        }
        return result
    }
}

public struct SceneViewLocalLight: Equatable, Sendable {
    public let light: SceneLocalLight
    public let localPosition: SIMD3<Float>

    /// Relative incident linear RGB before material response. Supply a sample in this view's
    /// local frame. Choose an origin close enough for Float spacing to resolve the light and sample.
    /// The apex receives peak intensity and the range boundary receives zero.
    public func radiance(at localSample: SIMD3<Float>) -> SIMD3<Float>? {
        guard localSample.x.isFinite, localSample.y.isFinite, localSample.z.isFinite else { return nil }
        // Widen before subtraction and squaring, including for very small authored ranges.
        let offset = SIMD3<Double>(localSample) - SIMD3<Double>(localPosition)
        let distanceSquared = simd_length_squared(offset)
        let range = Double(light.rangeMeters)
        guard distanceSquared < range * range else { return .zero }
        let fade = 1 - distanceSquared / (range * range)
        var attenuation = fade * fade / (1 + distanceSquared)
        if let cone = light.spotCone, distanceSquared > 0 {
            let axis = simd_normalize(SIMD3<Double>(cone.direction))
            let cosine = simd_dot(offset / sqrt(distanceSquared), axis)
            let outer = Double(cone.outerCosine)
            let t = min(1, max(0, (cosine - outer) / (Double(cone.innerCosine) - outer)))
            attenuation *= t * t * (3 - 2 * t)
        }
        return light.linearColor * Float(Double(light.intensity) * attenuation)
    }
}
