import Foundation

/// Caller-owned temporal state for one camera. Keep a separate value for each view.
/// The update holds its supplied environment and exposure constant over each interval.
public struct SceneAtmosphereExposure: Sendable {
    public struct Configuration: Equatable, Sendable {
        /// E-folding time for haze exposure in seconds.
        public let exposureTimeConstantSeconds: Double
        /// Wetting and drying rates in inverse seconds. Zero disables that process.
        public let wettingRatePerSecond: Double
        public let dryingRatePerSecond: Double

        public init?(exposureTimeConstantSeconds: Double, wettingRatePerSecond: Double,
                     dryingRatePerSecond: Double) {
            guard exposureTimeConstantSeconds.isFinite, (0.01...3600).contains(exposureTimeConstantSeconds),
                  wettingRatePerSecond.isFinite, (0...10).contains(wettingRatePerSecond),
                  dryingRatePerSecond.isFinite, (0...10).contains(dryingRatePerSecond) else { return nil }
            self.exposureTimeConstantSeconds = exposureTimeConstantSeconds
            self.wettingRatePerSecond = wettingRatePerSecond
            self.dryingRatePerSecond = dryingRatePerSecond
        }
    }

    public struct Sample: Equatable, Sendable {
        public let atmosphere: SceneAtmosphere
        /// Local rain intensity. Enclosed views always receive zero.
        public let rainIntensity: Float
        public let smoothedOutdoorExposure: Float
    }

    public static let maximumElapsedSeconds: Double = 60
    private let configuration: Configuration
    private var exposure: Double?
    private var surfaceWetness: Double?

    public init(configuration: Configuration) { self.configuration = configuration }

    /// Advances once on the caller's simulation timeline. A first sample or a cut snaps
    /// exposure and wetness to the supplied state, discarding history. On continuous updates,
    /// exponential integration makes subdivision equivalent for constant inputs, within
    /// floating-point rounding. Invalid input returns nil without mutating this value.
    /// Enclosure forces rain to zero immediately; existing wetness dries at the authored rate.
    public mutating func advance(profile: SceneAtmosphereProfile, state: EnvironmentState,
                                 outdoorExposure: Float, daylight: Float, enclosed: Bool,
                                 elapsedSeconds: Double, cut: Bool = false) -> Sample? {
        guard (0...1).contains(outdoorExposure), (0...1).contains(daylight),
              elapsedSeconds.isFinite, (0...Self.maximumElapsedSeconds).contains(elapsedSeconds) else { return nil }
        let target = enclosed ? 0.0 : Double(outdoorExposure)
        let rain = Double(state.weather.rainPermille) / 1000 * target
        let nextExposure: Double
        let nextWetness: Double
        if cut || exposure == nil || surfaceWetness == nil {
            nextExposure = target
            nextWetness = Double(state.weather.wetnessPermille) / 1000 * target
        } else {
            let exposureDecay = exp(-elapsedSeconds / configuration.exposureTimeConstantSeconds)
            nextExposure = target + (exposure! - target) * exposureDecay
            nextWetness = configuration.wetness(after: elapsedSeconds, from: surfaceWetness!, rain: rain)
        }
        let boundedExposure = Float(min(1, max(0, nextExposure)))
        guard let base = profile.sample(state: state, outdoorExposure: boundedExposure, daylight: daylight),
              let result = SceneAtmosphere(linearHazeColor: base.linearHazeColor,
                                            extinctionPerMeter: base.extinctionPerMeter,
                                            wetness: Float(min(1, max(0, nextWetness)))) else { return nil }
        exposure = nextExposure
        surfaceWetness = nextWetness
        return Sample(atmosphere: result, rainIntensity: Float(rain), smoothedOutdoorExposure: boundedExposure)
    }
}


extension SceneAtmosphereExposure.Configuration {
    fileprivate func wetness(after seconds: Double, from previous: Double, rain: Double) -> Double {
        // dw/dt = wetting * rain * (1 - w) - drying * w.
        let wetting = wettingRatePerSecond * rain
        let rate = wetting + dryingRatePerSecond
        guard rate > 0 else { return previous }
        let equilibrium = wetting / rate
        return equilibrium + (previous - equilibrium) * exp(-rate * seconds)
    }
}

/// One fixed receiver owned by a game cell. Camera cuts never reset this state.
/// Pass the resulting local wetness directly to surface contacts, without
/// applying the shelter fraction a second time.
public struct SurfaceMoisture: Sendable {
    private let configuration: SceneAtmosphereExposure.Configuration
    public private(set) var wetness: Double

    public init?(configuration: SceneAtmosphereExposure.Configuration, initialWetness: Double) {
        guard (0...1).contains(initialWetness) else { return nil }
        self.configuration = configuration
        wetness = initialWetness
    }

    @discardableResult
    public mutating func advance(weather: EnvironmentWeather, exposure: Double, seconds: Double) -> Bool {
        guard (0...1).contains(exposure),
              (0...SceneAtmosphereExposure.maximumElapsedSeconds).contains(seconds) else { return false }
        let rain = Double(weather.rainPermille) / 1000 * exposure
        wetness = min(1, max(0, configuration.wetness(after: seconds, from: wetness, rain: rain)))
        return true
    }
}
