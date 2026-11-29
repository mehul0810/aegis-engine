import simd

/// An analytic two-color distant environment for the opt-in material reference.
/// Radiance is linear and uncalibrated; this is not an image probe or production IBL.
public struct StreetEnvironment: Equatable, Sendable {
    public static let maximumRadiance: Float = 32
    public let upperRadiance: SIMD3<Float>
    public let lowerRadiance: SIMD3<Float>

    public init?(upperRadiance: SIMD3<Float>, lowerRadiance: SIMD3<Float>) {
        func valid(_ color: SIMD3<Float>) -> Bool {
            (0...Self.maximumRadiance).contains(color.x) && (0...Self.maximumRadiance).contains(color.y)
                && (0...Self.maximumRadiance).contains(color.z)
        }
        guard valid(upperRadiance), valid(lowerRadiance) else { return nil }
        self.upperRadiance = upperRadiance
        self.lowerRadiance = lowerRadiance
    }
}
