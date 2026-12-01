import Foundation

/// Computes an upward-facing normal from equally spaced opposite height samples.
public enum HeightfieldNormal {
    /// West and east lie along the negative and positive X axis. North and
    /// south lie along the negative and positive Z axis. Each spacing component
    /// is the distance from the center to either neighbor along that axis.
    public static func sample(west: Float, east: Float, north: Float, south: Float,
                              spacing: SIMD2<Float>) -> SIMD3<Float>? {
        guard west.isFinite, east.isFinite, north.isFinite, south.isFinite,
              spacing.x.isFinite, spacing.y.isFinite, spacing.x > 0, spacing.y > 0 else { return nil }
        let dx = (Double(east) - Double(west)) / (2 * Double(spacing.x))
        let dz = (Double(south) - Double(north)) / (2 * Double(spacing.y))
        let length = sqrt(dx * dx + dz * dz + 1)
        return SIMD3(Float(-dx / length), Float(1 / length), Float(-dz / length))
    }
}
