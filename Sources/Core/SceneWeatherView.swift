import Foundation

/// Opt-in coordination of existing weather exposure, physical receiver wetness
/// and the renderer's one bounded precipitation curtain. One instance per
/// view on the accepted simulation timeline; the game owns world geometry.
public struct SceneWeatherView: Sendable {
    public struct Curtain: Sendable {
        public let minimum: WorldPosition
        public let maximum: WorldPosition
        public let fallPeriodMilliseconds: UInt64
        public let windResponse: Double
        public let maximumStreaks: Int
        public let visibilityMask: UInt64

        public init?(minimum: WorldPosition, maximum: WorldPosition, fallSpeedMetersPerSecond: Double,
                     windResponse: Double, maximumStreaks: Int, visibilityMask: UInt64 = .max) {
            guard (0.1...100).contains(fallSpeedMetersPerSecond), (0...1).contains(windResponse),
                  SceneRainVolume(minimum: minimum, maximum: maximum, phase: 0, intensity: 0,
                                  streaks: maximumStreaks, visibilityMask: visibilityMask) != nil else { return nil }
            let span = maximum.meters - minimum.meters
            self.minimum = minimum
            self.maximum = maximum
            fallPeriodMilliseconds = UInt64((span.y * 1000 / fallSpeedMetersPerSecond).rounded())
            self.windResponse = windResponse
            self.maximumStreaks = maximumStreaks
            self.visibilityMask = visibilityMask
        }

        fileprivate func volume(weather: EnvironmentWeather, intensity: Float,
                                elapsedMilliseconds: UInt64, grantedStreaks: Int) -> SceneRainVolume? {
            let span = maximum.meters - minimum.meters
            let driftSeconds = Double(fallPeriodMilliseconds) / 1000
            func drift(_ wind: Int, limit: Double) -> Float {
                // Round the valid bound downward before converting to Float.
                let rounded = Float(limit)
                let cap = Double(rounded) > limit ? rounded.nextDown : rounded
                return Float(min(Double(cap), max(-Double(cap), Double(wind) * 0.01 * driftSeconds * windResponse)))
            }
            return SceneRainVolume(minimum: minimum, maximum: maximum,
                phase: Float(elapsedMilliseconds % fallPeriodMilliseconds) / Float(fallPeriodMilliseconds),
                intensity: intensity, streaks: min(maximumStreaks, grantedStreaks), visibilityMask: visibilityMask,
                driftMeters: SIMD2(drift(weather.windXCentimetersPerSecond, limit: min(span.x, span.y) * 0.5),
                                   drift(weather.windZCentimetersPerSecond, limit: min(span.z, span.y) * 0.5)))
        }
    }

    public struct Presentation: Equatable, Sendable {
        public let reflectsWetSurfaces: Bool
        public let usesHazeBackground: Bool
        public let usesWetnessMask: Bool
        public let skylight: SceneAtmosphere.Skylight?

        public init(reflectsWetSurfaces: Bool = false, usesHazeBackground: Bool = false,
                    usesWetnessMask: Bool = false, skylight: SceneAtmosphere.Skylight? = nil) {
            self.reflectsWetSurfaces = reflectsWetSurfaces
            self.usesHazeBackground = usesHazeBackground
            self.usesWetnessMask = usesWetnessMask
            self.skylight = skylight
        }
    }

    public struct HeightFallback: Equatable, Sendable {
        public let profile: SceneHeightFog
        public let representativePath: SceneHeightFog.Path
        public init(profile: SceneHeightFog, representativePath: SceneHeightFog.Path) {
            self.profile = profile
            self.representativePath = representativePath
        }
    }

    public struct Sample: Equatable, Sendable {
        /// Ready for the existing RenderSceneSnapshot atmosphere/rain fields.
        public let atmosphere: SceneAtmosphere
        public let rain: SceneRainVolume?
        public let rainIntensity: Float
        public let smoothedOutdoorExposure: Float
    }

    private var exposure: SceneAtmosphereExposure

    public init(configuration: SceneAtmosphereExposure.Configuration) {
        exposure = SceneAtmosphereExposure(configuration: configuration)
    }

    /// State and both elapsed arguments come from the accepted simulation
    /// timeline, not frame rate. Surface can supply a fixed receiver's
    /// already-sheltered moisture; camera cuts never mutate this value.
    /// Enclosure suppresses the rain draw immediately, and zero granted
    /// streaks suppresses visuals without changing any physical weather signal.
    /// Invalid inputs or a failed preparation leave view history untouched.
    public mutating func advance(profile: SceneAtmosphereProfile, state: EnvironmentState,
                                 outdoorExposure: Float, enclosed: Bool, elapsedSeconds: Double,
                                 elapsedMilliseconds: UInt64, grantedStreaks: Int,
                                 curtain: Curtain?, surface: SurfaceMoisture? = nil,
                                 daylight: Float? = nil, presentation: Presentation = Presentation(),
                                 heightFallback: HeightFallback? = nil, cut: Bool = false) -> Sample? {
        guard (0...SceneRainVolume.maximumStreaks).contains(grantedStreaks) else { return nil }
        var staged = exposure
        guard let base = staged.advance(profile: profile, state: state, outdoorExposure: outdoorExposure,
                  daylight: daylight ?? state.daylightFraction, enclosed: enclosed,
                  elapsedSeconds: elapsedSeconds, cut: cut),
              let atmosphere = SceneAtmosphere(linearHazeColor: base.atmosphere.linearHazeColor,
                    extinctionPerMeter: base.atmosphere.extinctionPerMeter,
                    wetness: surface.map { Float($0.wetness) } ?? base.atmosphere.wetness,
                    reflectsWetSurfaces: presentation.reflectsWetSurfaces,
                    usesHazeBackground: presentation.usesHazeBackground,
                    usesWetnessMask: presentation.usesWetnessMask, skylight: presentation.skylight) else { return nil }
        let rain: SceneRainVolume?
        if let curtain, grantedStreaks > 0, base.rainIntensity > 0, !enclosed {
            guard let volume = curtain.volume(weather: state.weather, intensity: base.rainIntensity,
                elapsedMilliseconds: elapsedMilliseconds, grantedStreaks: grantedStreaks) else { return nil }
            rain = volume
        } else {
            rain = nil
        }
        let presented: SceneAtmosphere
        if let heightFallback {
            guard let equivalent = heightFallback.profile.fallback(atmosphere: atmosphere,
                along: heightFallback.representativePath) else { return nil }
            presented = equivalent
        } else {
            presented = atmosphere
        }
        exposure = staged
        return Sample(atmosphere: presented, rain: rain, rainIntensity: base.rainIntensity,
                      smoothedOutdoorExposure: base.smoothedOutdoorExposure)
    }
}
