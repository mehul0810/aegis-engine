import simd

/// Conservative test for static batches, with clip depth in [0,w].
/// Bounds and the supplied transform must use the same coordinate space.
public struct StaticClipBounds: Sendable {
    public let minimum: SIMD3<Float>
    public let maximum: SIMD3<Float>

    public init?(minimum: SIMD3<Float>, maximum: SIMD3<Float>) {
        for i in 0..<3 {
            guard minimum[i].isFinite, maximum[i].isFinite, minimum[i] <= maximum[i] else { return nil }
        }
        self.minimum = minimum
        self.maximum = maximum
    }

    /// Reject only if the entire box lies beyond one plane. No perspective divide.
    public func outside(_ transform: simd_float4x4) -> Bool {
        var low = transform.columns.3
        var high = low
        var magnitude = simd_max(low, -low)
        for axis in 0..<3 {
            let a = transform[axis] * minimum[axis]
            let b = transform[axis] * maximum[axis]
            low += simd_min(a, b)
            high += simd_max(a, b)
            magnitude += simd_max(simd_max(a, -a), simd_max(b, -b))
        }
        // Allow for float cancellation in both the CPU interval and GPU transform.
        for i in 0..<4 where !magnitude[i].isFinite { return false }
        let margin = max(1, magnitude.max()) * (16 * Float.ulpOfOne)
        let w = high.w + margin
        return low.x > w || low.y > w || low.z > w
            || high.x < -w || high.y < -w || high.z < -margin
    }
}
