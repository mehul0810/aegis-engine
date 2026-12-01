import simd

/// Shape-preserving interpolation of uniformly spaced, three-component position keys.
public enum MonotoneCubic {
    /// Samples the segment from `start` to `end` using adjacent keys to determine
    /// its endpoint tangents. All keys must be finite and `progress` must be finite
    /// in 0...1. The caller selects boundary keys and any loop wrapping.
    ///
    /// Each component stays within its segment endpoints. Tangents use the harmonic
    /// mean of same-sign adjacent secants and are zero at extrema. Reusing the same
    /// adjacent keys at each segment boundary gives a shared first derivative.
    /// Finite Float keys use Double intermediates to avoid overflow or underflow.
    public static func sample(previous: SIMD3<Float>, start: SIMD3<Float>,
                              end: SIMD3<Float>, next: SIMD3<Float>,
                              progress: Float) -> SIMD3<Float>? {
        guard progress.isFinite, (0...1).contains(progress),
              (0..<3).allSatisfy({ previous[$0].isFinite && start[$0].isFinite &&
                  end[$0].isFinite && next[$0].isFinite }) else { return nil }
        if progress == 0 { return start }
        if progress == 1 { return end }

        let t = Double(progress)
        func component(_ i: Int) -> Float {
            let p = Double(previous[i])
            let a = Double(start[i])
            let b = Double(end[i])
            let n = Double(next[i])
            let secant = b - a
            func tangent(_ left: Double, _ right: Double) -> Double {
                guard (left > 0 && right > 0) || (left < 0 && right < 0) else { return 0 }
                return 2 * left * right / (left + right)
            }
            let m0 = tangent(a - p, secant)
            let m1 = tangent(secant, n - b)
            let value = a + t * (m0 + t * (3 * secant - 2 * m0 - m1 + t * (m0 + m1 - 2 * secant)))
            return Float(min(max(value, min(a, b)), max(a, b)))
        }
        return SIMD3(component(0), component(1), component(2))
    }
}
