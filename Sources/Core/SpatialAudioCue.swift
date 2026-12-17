import simd

/// A short cue's stereo gains and pitch at the instant of admission.
/// The caller owns geometry queries and supplies one coherent local frame.
public struct SpatialAudioCue: Equatable, Sendable {
    public let gain: SIMD2<Float>
    public let playbackRate: Float

    /// Offset is source minus listener in metres. Velocities are in metres
    /// per second in the same frame, each limited to 85 m/s. The listener's
    /// right axis must be unit length within 0.001. Obstruction ranges from
    /// clear (0) to fully obstructed (1), with 20% amplitude transmitted.
    public init?(offset: SIMD3<Float>, listenerRight: SIMD3<Float>,
                 listenerVelocity: SIMD3<Float> = .zero, sourceVelocity: SIMD3<Float> = .zero,
                 obstruction: Float = 0, level: Float = 1, pitch: Float = 1) {
        let distance = simd_length(offset)
        let axisLength = simd_length(listenerRight)
        guard distance.isFinite, (0.999...1.001).contains(axisLength),
              simd_length_squared(listenerVelocity) <= 85 * 85,
              simd_length_squared(sourceVelocity) <= 85 * 85,
              (0...1).contains(level), (0...1).contains(obstruction),
              (0.5...2).contains(pitch) else { return nil }

        // Below 1 mm, center the cue and disable radial motion.
        let direction = distance < 0.001 ? SIMD3<Float>.zero : offset / distance
        let pan = max(-1, min(1, simd_dot(direction, listenerRight / axisLength)))
        let amplitude = level * (1 - 0.8 * obstruction) / max(1, distance)
        gain = amplitude * SIMD2<Float>(((1 - pan) / 2).squareRoot(), ((1 + pan) / 2).squareRoot())

        let receiverSpeed = 343 + simd_dot(listenerVelocity, direction)
        let emitterSpeed = 343 + simd_dot(sourceVelocity, direction)
        playbackRate = max(0.5, min(2, pitch * (receiverSpeed / emitterSpeed)))
    }
}
