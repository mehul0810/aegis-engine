import simd

/// Acceleration-limited planar velocity for a fixed simulation step.
public enum PlanarVelocity {
    /// Advances toward the requested velocity by at most acceleration * duration.
    /// Invalid or unrepresentable inputs return nil without modifying caller state.
    public static func advance(
        current: SIMD2<Float>, target: SIMD2<Float>, acceleration: Float, duration: Float
    ) -> SIMD2<Float>? {
        guard current.x.isFinite, current.y.isFinite, target.x.isFinite, target.y.isFinite,
              acceleration.isFinite, acceleration >= 0, duration.isFinite, duration > 0 else { return nil }
        let delta = SIMD2<Double>(Double(target.x) - Double(current.x), Double(target.y) - Double(current.y))
        let distance = simd_length(delta)
        let limit = Double(acceleration) * Double(duration)
        guard distance.isFinite, limit.isFinite else { return nil }
        if distance <= limit || distance == 0 { return target }
        let result = SIMD2<Double>(Double(current.x), Double(current.y)) + delta * (limit / distance)
        guard abs(result.x) <= Double(Float.greatestFiniteMagnitude),
              abs(result.y) <= Double(Float.greatestFiniteMagnitude) else { return nil }
        return SIMD2<Float>(Float(result.x), Float(result.y))
    }
}
