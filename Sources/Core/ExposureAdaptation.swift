import Foundation

/// Rate-limited exposure in stops, driven by scene-linear luminance supplied by the caller.
public struct ExposureAdaptation: Equatable, Sendable {
    public static let supportedStops: ClosedRange<Float> = -8...8

    public private(set) var stops: Float
    private let initialStops: Float
    private let targetLuminance: Float
    private let brightenRate: Float
    private let darkenRate: Float

    public init?(initialStops: Float = 0, targetLuminance: Float = 0.18,
                 brightenStopsPerSecond: Float = 2, darkenStopsPerSecond: Float = 4) {
        guard initialStops.isFinite, Self.supportedStops.contains(initialStops),
              targetLuminance.isFinite, (0.001...1).contains(targetLuminance),
              brightenStopsPerSecond.isFinite, (0.1...16).contains(brightenStopsPerSecond),
              darkenStopsPerSecond.isFinite, (0.1...16).contains(darkenStopsPerSecond) else { return nil }
        self.initialStops = initialStops
        stops = initialStops
        self.targetLuminance = targetLuminance
        brightenRate = brightenStopsPerSecond
        darkenRate = darkenStopsPerSecond
    }

    /// Black or unavailable readings hold the previous exposure. A delayed frame
    /// advances by at most 100 ms so a single hitch cannot cause a large adjustment.
    @discardableResult
    public mutating func update(luminance: Float?, elapsedSeconds: Float) -> Float {
        guard let luminance, luminance.isFinite, luminance > 0,
              elapsedSeconds.isFinite, elapsedSeconds > 0 else { return stops }
        let elapsed = min(elapsedSeconds, 0.1)
        let range = Self.supportedStops
        let target = min(range.upperBound, max(range.lowerBound, log2f(targetLuminance) - log2f(luminance)))
        let change = min(brightenRate * elapsed, max(-darkenRate * elapsed, target - stops))
        stops = min(range.upperBound, max(range.lowerBound, stops + change))
        return stops
    }

    public mutating func reset() { stops = initialStops }
}
