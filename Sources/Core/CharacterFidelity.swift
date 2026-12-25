/// Presentation sampling only. The caller must advance gameplay on every accepted
/// tick, including when no pose is requested. Distance thresholds are in metres.
public struct CharacterFidelity: Sendable {
    public enum Tier: String, Sendable { case hero, nearby, distant, dormant }
    public struct Sample: Sendable {
        public let tier: Tier
        public let firstTick: UInt64
        public let lastTick: UInt64
        public let blend: Float
    }
    private let close: Double
    private let far: Double

    public init?(closeMetres: Double, farMetres: Double) {
        guard closeMetres > 0, farMetres > closeMetres, farMetres.isFinite else { return nil }
        close = closeMetres
        far = farMetres
    }

    /// Interpolate between bracketing keys instead of displaying a staircase of held
    /// poses. Never request a key past the end of a finite take, even at UInt64.max.
    public func sample(_ actor: SimulationRelevance, tick: UInt64, lastTick: UInt64,
                       load: AdaptiveDetail.Tier, cut: Bool = false) -> Sample? {
        guard tick <= lastTick, actor.distance >= 0, actor.predictedDistance >= 0,
              actor.distance.isFinite, actor.predictedDistance.isFinite else { return nil }
        let distance = min(actor.distance, actor.predictedDistance)
        let tier: Tier
        if actor.critical { tier = .hero }
        else if !actor.visible { tier = .dormant }
        else if distance < close && load == .full { tier = .hero }
        else if distance < far && load != .constrained { tier = .nearby }
        else { tier = .distant }
        let stride: UInt64
        switch tier {
        case .hero, .dormant: stride = 1
        case .nearby: stride = 2
        case .distant: stride = load == .constrained ? 6 : 4
        }
        let a = cut ? tick : tick - tick % stride
        let b = tick == a ? a : a + min(lastTick - a, stride)
        return Sample(tier: tier, firstTick: a, lastTick: b, blend: b == a ? 0 : Float(tick-a) / Float(b-a))
    }
}
