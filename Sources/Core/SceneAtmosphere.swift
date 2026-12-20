import Foundation
import simd

/// A homogeneous, view-wide atmosphere in linear RGB. It does not encode a sky,
/// precipitation, shadowing or spatially varying volumes.
public struct SceneAtmosphere: Equatable, Sendable {
    /// Optional incident radiance gradient for snapshot raster PBR. Independent of fog density.
    public struct Skylight: Equatable, Sendable {
        public let zenith, ground: SIMD3<Float>
        public init?(zenith: SIMD3<Float>, ground: SIMD3<Float>) {
            guard (0..<3).allSatisfy({ (0...16).contains(zenith[$0]) && (0...16).contains(ground[$0]) })
            else { return nil }
            self.zenith = zenith
            self.ground = ground
        }
    }
    public let skylight: Skylight?
    public let linearHazeColor: SIMD3<Float>
    /// Beer–Lambert extinction coefficient in inverse metres.
    public let extinctionPerMeter: Float
    public let wetness: Float
    /// Opt in to a thin water layer on upward-facing metallic-roughness surfaces.
    /// The haze color serves as the distant sky radiance approximation.
    public let reflectsWetSurfaces: Bool
    /// Request a matching distant background from the native snapshot host.
    public let usesHazeBackground: Bool
    /// Multiply wetness by the linear metallic-roughness texture alpha in mapped
    /// snapshot materials. Missing maps retain full exposure to rain.
    public let usesWetnessMask: Bool

    public init?(linearHazeColor: SIMD3<Float>, extinctionPerMeter: Float, wetness: Float) {
        self.init(linearHazeColor: linearHazeColor, extinctionPerMeter: extinctionPerMeter,
                  wetness: wetness, reflectsWetSurfaces: false)
    }

    public init?(linearHazeColor: SIMD3<Float>, extinctionPerMeter: Float, wetness: Float,
                 reflectsWetSurfaces: Bool, usesHazeBackground: Bool = false) {
        self.init(linearHazeColor: linearHazeColor, extinctionPerMeter: extinctionPerMeter,
                  wetness: wetness, reflectsWetSurfaces: reflectsWetSurfaces,
                  usesHazeBackground: usesHazeBackground, usesWetnessMask: false)
    }

    public init?(linearHazeColor: SIMD3<Float>, extinctionPerMeter: Float, wetness: Float,
                 reflectsWetSurfaces: Bool, usesHazeBackground: Bool, usesWetnessMask: Bool) {
        self.init(linearHazeColor: linearHazeColor, extinctionPerMeter: extinctionPerMeter, wetness: wetness,
                  reflectsWetSurfaces: reflectsWetSurfaces, usesHazeBackground: usesHazeBackground,
                  usesWetnessMask: usesWetnessMask, skylight: nil)
    }

    public init?(linearHazeColor: SIMD3<Float>, extinctionPerMeter: Float, wetness: Float,
                 reflectsWetSurfaces: Bool, usesHazeBackground: Bool, usesWetnessMask: Bool,
                 skylight: Skylight?) {
        self.skylight = skylight
        guard (0...1).contains(linearHazeColor.x), (0...1).contains(linearHazeColor.y),
              (0...1).contains(linearHazeColor.z), (0...1).contains(extinctionPerMeter),
              (0...1).contains(wetness) else { return nil }
        self.linearHazeColor = linearHazeColor
        self.extinctionPerMeter = extinctionPerMeter
        self.wetness = wetness
        self.reflectsWetSurfaces = reflectsWetSurfaces
        self.usesHazeBackground = usesHazeBackground
        self.usesWetnessMask = usesWetnessMask
    }

    /// A zero-effect setting suitable for existing scenes.
    public static let neutral = SceneAtmosphere(linearHazeColor: .zero, extinctionPerMeter: 0, wetness: 0)!

    /// Fraction of radiance transmitted over a nonnegative distance in metres.
    public func transmittance(distanceMeters: Float) -> Float? {
        guard distanceMeters.isFinite, distanceMeters >= 0 else { return nil }
        return exp(-extinctionPerMeter * distanceMeters)
    }
}

/// Caller-authored clear and storm endpoints. Daylight and exposure are explicit,
/// so games own solar direction and the treatment of sheltered spaces.
public struct SceneAtmosphereProfile: Equatable, Sendable {
    public struct Endpoint: Equatable, Sendable {
        public let dayHazeColor: SIMD3<Float>
        public let nightHazeColor: SIMD3<Float>
        public let extinctionPerMeter: Float

        public init?(dayHazeColor: SIMD3<Float>, nightHazeColor: SIMD3<Float>, extinctionPerMeter: Float) {
            guard SceneAtmosphere(linearHazeColor: dayHazeColor, extinctionPerMeter: extinctionPerMeter, wetness: 0) != nil,
                  SceneAtmosphere(linearHazeColor: nightHazeColor, extinctionPerMeter: extinctionPerMeter, wetness: 0) != nil
            else { return nil }
            self.dayHazeColor = dayHazeColor
            self.nightHazeColor = nightHazeColor
            self.extinctionPerMeter = extinctionPerMeter
        }
    }

    public let clear: Endpoint
    public let storm: Endpoint

    public init(clear: Endpoint, storm: Endpoint) {
        self.clear = clear
        self.storm = storm
    }

    /// Samples deterministically from the immutable weather state. Rain blends authored
    /// endpoints, while the independent wetness signal controls surface wetness.
    /// `outdoorExposure` and `daylight` are caller-authored fractions in 0...1.
    public func sample(state: EnvironmentState, outdoorExposure: Float, daylight: Float) -> SceneAtmosphere? {
        guard (0...1).contains(outdoorExposure), (0...1).contains(daylight) else { return nil }
        let rain = Float(state.weather.rainPermille) / 1000
        let wetness = Float(state.weather.wetnessPermille) / 1000 * outdoorExposure
        func blend(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ t: Float) -> SIMD3<Float> {
            a * (1 - t) + b * t
        }
        let clearColor = blend(clear.nightHazeColor, clear.dayHazeColor, daylight)
        let stormColor = blend(storm.nightHazeColor, storm.dayHazeColor, daylight)
        let extinction = (clear.extinctionPerMeter * (1 - rain) + storm.extinctionPerMeter * rain) * outdoorExposure
        return SceneAtmosphere(linearHazeColor: blend(clearColor, stormColor, rain),
                               extinctionPerMeter: extinction, wetness: wetness)
    }
}
