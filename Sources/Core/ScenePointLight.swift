import simd

/// One bounded local emitter for the reference scene; no shadows or indirect lighting.
public struct ScenePointLight: Equatable, Sendable {
    public let position: SIMD3<Float>
    public let linearColor: SIMD3<Float>
    public let range: Float
    public let intensity: Float
    public let region: Bounds

    public init?(position: SIMD3<Float>, linearColor: SIMD3<Float>, range: Float,
                 intensity: Float, region: Bounds) {
        guard (-1024...1024).contains(position.x), (0...128).contains(position.y),
              (-1024...1024).contains(position.z), (0...1).contains(linearColor.x),
              (0...1).contains(linearColor.y), (0...1).contains(linearColor.z),
              (0.25...32).contains(range), (0...8).contains(intensity),
              region.contains([position.x, position.z]), region.lower.x >= -1024,
              region.lower.y >= -1024, region.upper.x <= 1024, region.upper.y <= 1024,
              region.lower.x < region.upper.x, region.lower.y < region.upper.y
        else { return nil }
        self.position = position
        self.linearColor = linearColor
        self.range = range
        self.intensity = intensity
        self.region = region
    }
}
