extension FacialPerformance.Sample {
    /// Normalized travel toward closure for a two-lid rig. Positive pitch
    /// looks up. A full blink takes precedence over gaze and expression.
    public func eyelidTravel(pitchRadians: Float) -> (upper: Float, lower: Float)? {
        guard (-Float.pi / 2...Float.pi / 2).contains(pitchRadians) else { return nil }
        let down = min(1, max(0, -pitchRadians / 0.4))
        let up = min(1, max(0, pitchRadians / 0.4))
        let upper = 0.32 * down
        let lower = 0.12 * up + 0.14 * max(0, smile)
        return (blink + (1 - blink) * upper, blink + (1 - blink) * lower)
    }
}
