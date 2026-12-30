import Foundation

/// A critically damped response to a target held constant during each step.
public struct DampedResponse3: Sendable {
    public private(set) var value: SIMD3<Float> = .zero
    public private(set) var velocity: SIMD3<Float> = .zero

    public init() {}

    /// Resolve one-sided contact in a guide's local frame after integration.
    /// The plane faces +Z. Preserve sliding motion and outward velocity.
    /// Returns nil for an invalid plane without changing state.
    public mutating func resolveFrontContact(minimumZ: Float) -> Bool? {
        guard minimumZ.isFinite else { return nil }
        guard value.z <= minimumZ else { return false }
        value.z = minimumZ
        velocity.z = max(0, velocity.z)
        return true
    }

    /// Advances the response using the exact constant-target solution.
    /// Invalid inputs or an unrepresentable result leave both state vectors unchanged.
    @discardableResult
    public mutating func advance(toward target: SIMD3<Float>, angularFrequency: Float, seconds: Float) -> Bool {
        guard target.x.isFinite, target.y.isFinite, target.z.isFinite,
              angularFrequency.isFinite, angularFrequency > 0,
              seconds.isFinite, seconds >= 0 else { return false }
        guard seconds > 0 else { return true }

        let omega = Double(angularFrequency)
        let time = Double(seconds)
        let phase = omega * time
        let decay = exp(-phase)
        // The series avoids subtracting nearly equal values for very short steps.
        let weight = phase < 0.001
            ? phase * phase * (0.5 + phase * (-1.0 / 3 + phase * (0.125 - phase / 30)))
            : -expm1(-phase) - phase * decay
        let limit = Double(Float.greatestFiniteMagnitude)
        var nextValue = SIMD3<Float>.zero
        var nextVelocity = SIMD3<Float>.zero
        for axis in 0..<3 {
            let displacement = Double(target[axis]) - Double(value[axis])
            let initialVelocity = Double(velocity[axis])
            // Anchor to the nearer endpoint to retain small values when the
            // other endpoint is many orders of magnitude larger.
            let position: Double
            if weight < 0.5 {
                position = Double(value[axis]) + displacement * weight + initialVelocity * time * decay
            } else {
                position = Double(target[axis]) - displacement * (1 + phase) * decay + initialVelocity * time * decay
            }
            let speed = initialVelocity * (1 - phase) * decay + omega * displacement * phase * decay
            guard position.isFinite, speed.isFinite, abs(position) <= limit, abs(speed) <= limit
            else { return false }
            nextValue[axis] = Float(position)
            nextVelocity[axis] = Float(speed)
        }
        value = nextValue
        velocity = nextVelocity
        return true
    }
}
