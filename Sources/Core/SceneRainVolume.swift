/// A game-placed rectangular curtain of precipitation shared by selected views.
/// Phase advances from 0 to 1 for one fall through the volume. The caller owns
/// the clock. Surface wetness can persist independently after rain stops.
public struct SceneRainVolume: Equatable, Sendable {
    public static let maximumStreaks = 4096
    public let minimum: WorldPosition
    public let maximum: WorldPosition
    public let phase: Float
    public let intensity: Float
    public let streaks: Int
    public let visibilityMask: UInt64
    /// Maximum X/Z displacement in metres over one fall. Zero keeps the
    /// uniform vertical curtain. Smaller drops follow more of the drift.
    public let driftMeters: SIMD2<Float>

    public init?(minimum: WorldPosition, maximum: WorldPosition, phase: Float,
                 intensity: Float, streaks: Int, visibilityMask: UInt64 = .max) {
        self.init(minimum: minimum, maximum: maximum, phase: phase, intensity: intensity,
                  streaks: streaks, visibilityMask: visibilityMask, driftMeters: .zero)
    }

    public init?(minimum: WorldPosition, maximum: WorldPosition, phase: Float,
                 intensity: Float, streaks: Int, visibilityMask: UInt64 = .max, driftMeters: SIMD2<Float>) {
        let span = maximum.meters - minimum.meters
        guard abs(Double(driftMeters.x)) <= min(span.x, span.y) * 0.5,
              abs(Double(driftMeters.y)) <= min(span.z, span.y) * 0.5 else { return nil }
        self.driftMeters = driftMeters
        guard (0...1).contains(phase), (0...1).contains(intensity),
              (1...Self.maximumStreaks).contains(streaks),
              (0..<3).allSatisfy({ (0.5...128).contains(span[$0]) }) else { return nil }
        self.minimum = minimum
        self.maximum = maximum
        self.phase = phase == 1 ? 0 : phase
        self.intensity = intensity
        self.streaks = streaks
        self.visibilityMask = visibilityMask
    }
}
