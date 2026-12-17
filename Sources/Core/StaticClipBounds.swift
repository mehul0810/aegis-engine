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

/// Metal clip planes shared by static batches in one pass. Unlike independent
/// component intervals, these preserve the correlation of x, y and z with w.
public struct StaticClipPlanes: Sendable {
    private let positive: simd_double4x4
    private let negative: simd_double4x4
    private let magnitude: SIMD4<Double>

    public init?(worldToClip matrix: simd_float4x4) {
        var plus = matrix_identity_double4x4
        var minus = plus
        var scale = SIMD4<Double>.zero
        for i in 0..<4 {
            let column = SIMD4<Double>(matrix[i])
            guard (0..<4).allSatisfy({ column[$0].isFinite && !matrix[i][$0].isSubnormal }) else { return nil }
            let w = SIMD4<Double>(repeating: column.w)
            plus[i] = column + w
            plus[i].z = column.z // near plane is z >= 0
            minus[i] = w - column
            scale[i] = simd_abs(column).max()
        }
        positive = plus
        negative = minus
        magnitude = scale
    }

    /// Reject only when every corner is strictly outside the same plane.
    /// Guard against cancellation in the original GPU dot products, before
    /// combining rows. Keep uncertain or overflowing transforms visible.
    public func excludes(_ bounds: StaticClipBounds) -> Bool {
        let a = SIMD3<Double>(bounds.minimum)
        let b = SIMD3<Double>(bounds.maximum)
        let extent = simd_max(simd_abs(a), simd_abs(b))
        let scale = simd_dot(magnitude, SIMD4(extent, 1))
        guard scale < Double(Float.greatestFiniteMagnitude) * 0.5 else { return false }
        // A shader may flush a subnormal position to zero. Bound that error
        // for both clip components, including interior vertices of the box.
        let flush = 2 * Double(Float.leastNormalMagnitude) * (magnitude.x + magnitude.y + magnitude.z)
        let margin = max(1, scale) * (32 * Double(Float.ulpOfOne)) + flush
        func outside(_ planes: simd_double4x4) -> Bool {
            var support = planes.columns.3
            for i in 0..<3 {
                support += simd_max(planes[i] * a[i], planes[i] * b[i])
            }
            return min(support.x, support.y, support.z) < -margin
        }
        return outside(positive) || outside(negative)
    }
}
