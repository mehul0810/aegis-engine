/// Game-authored transient tactile feedback parameters. No audio, continuous
/// vibration, hardware selection or gameplay consequences are defined here.
public struct ControllerFeedbackPulse: Equatable, Sendable {
    public let intensity: Float
    public let sharpness: Float

    public init?(intensity: Float, sharpness: Float) {
        guard intensity.isFinite, sharpness.isFinite,
              (0...1).contains(intensity), (0...1).contains(sharpness) else { return nil }
        self.intensity = intensity
        self.sharpness = sharpness
    }
}
