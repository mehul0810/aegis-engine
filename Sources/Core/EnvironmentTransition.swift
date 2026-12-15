/// One renderer-independent weather sample. Wind components are velocities along
/// world +X and +Z in cm/s, each limited to ±100 m/s for this reference.
/// Rain intensity and surface wetness are independent fractions in thousandths.
public struct EnvironmentWeather: Equatable, Sendable {
    public let windXCentimetersPerSecond: Int
    public let windZCentimetersPerSecond: Int
    public let rainPermille: Int
    public let wetnessPermille: Int

    public init?(windXCentimetersPerSecond: Int, windZCentimetersPerSecond: Int,
                 rainPermille: Int, wetnessPermille: Int) {
        guard (-10_000...10_000).contains(windXCentimetersPerSecond),
              (-10_000...10_000).contains(windZCentimetersPerSecond),
              (0...1000).contains(rainPermille), (0...1000).contains(wetnessPermille)
        else { return nil }
        self.windXCentimetersPerSecond = windXCentimetersPerSecond
        self.windZCentimetersPerSecond = windZCentimetersPerSecond
        self.rainPermille = rainPermille
        self.wetnessPermille = wetnessPermille
    }
}

/// A synthetic 24-hour day, independent of calendar dates and time zones.
public struct EnvironmentState: Equatable, Sendable {
    /// Identifies the units, quantization, day length and transition semantics.
    public static let version = 1
    public let millisecondOfDay: Int
    public let weather: EnvironmentWeather
}

/// A single authored linear transition, sampled from its start on the caller's
/// simulation timeline. Multiple consumers can read the same immutable state.
public struct EnvironmentTransition: Sendable {
    public static let millisecondsPerDay = 86_400_000
    private let startMillisecondOfDay: Int
    private let durationMilliseconds: Int
    private let start: EnvironmentWeather
    private let end: EnvironmentWeather

    public init?(startMillisecondOfDay: Int, durationMilliseconds: Int,
                 from start: EnvironmentWeather, to end: EnvironmentWeather) {
        guard (0..<Self.millisecondsPerDay).contains(startMillisecondOfDay),
              (1...Self.millisecondsPerDay).contains(durationMilliseconds) else { return nil }
        self.startMillisecondOfDay = startMillisecondOfDay
        self.durationMilliseconds = durationMilliseconds
        self.start = start
        self.end = end
    }

    /// Convert total accepted simulation time to milliseconds once per sample.
    /// Rounding a fractional step (such as 1/60 s) separately each tick causes drift.
    /// Time of day wraps at midnight. Weather holds its endpoint after the duration.
    /// Round each change toward zero (toward its starting value) before adding it.
    public func sample(elapsedMilliseconds: UInt64) -> EnvironmentState {
        let offset = Int(elapsedMilliseconds % UInt64(Self.millisecondsPerDay))
        let time = (startMillisecondOfDay + offset) % Self.millisecondsPerDay
        let progress = Int(min(elapsedMilliseconds, UInt64(durationMilliseconds)))
        func interpolate(_ a: Int, _ b: Int) -> Int {
            // Bounds limit the product to 20,000 × 86,400,000 on supported 64-bit platforms.
            a + (b - a) * progress / durationMilliseconds
        }
        let weather = EnvironmentWeather(
            windXCentimetersPerSecond: interpolate(start.windXCentimetersPerSecond, end.windXCentimetersPerSecond),
            windZCentimetersPerSecond: interpolate(start.windZCentimetersPerSecond, end.windZCentimetersPerSecond),
            rainPermille: interpolate(start.rainPermille, end.rainPermille),
            wetnessPermille: interpolate(start.wetnessPermille, end.wetnessPermille)
        )! // Interpolation stays within the two validated endpoints.
        return EnvironmentState(millisecondOfDay: time, weather: weather)
    }
}

extension EnvironmentState {
    /// Synthetic day with sunrise at 06:00, noon peak and sunset at 18:00.
    public var daylightFraction: Float {
        max(0, 1 - Float(abs(millisecondOfDay - 43_200_000)) / 21_600_000)
    }

    /// Triangular tide relative to a game-owned datum, two cycles per day.
    /// Amplitude is a local displacement in metres, independent of world size.
    public func tideOffsetMeters(amplitude: Double) -> Double? {
        guard (0...100).contains(amplitude) else { return nil }
        let phase = millisecondOfDay % 43_200_000
        return amplitude * (1 - Double(abs(phase - 21_600_000)) / 10_800_000)
    }
}
