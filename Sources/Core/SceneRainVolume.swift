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

    public init?(minimum: WorldPosition, maximum: WorldPosition, phase: Float,
                 intensity: Float, streaks: Int, visibilityMask: UInt64 = .max) {
        let span = maximum.meters - minimum.meters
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
