import AegisCore
import AegisMetal
import Foundation

/// A sample gameplay query at the verified lane hit, not a Jolt material change.
struct RouteWeather: Equatable {
    let atmosphere: SceneAtmosphere
    let gripPermille: Int

    /// Can the actor brake from its 7.5 m/s route speed within four metres?
    var canStopInLane: Bool {
        let deceleration = 9.81 * Double(gripPermille) / 1000
        return 7.5 * 7.5 / (2 * deceleration) <= 4
    }

    static func stormSample(tick: Int) throws -> (SceneAtmosphereProfile, EnvironmentState) {
        guard let dry = EnvironmentWeather(windXCentimetersPerSecond: 0, windZCentimetersPerSecond: 0,
                                           rainPermille: 0, wetnessPermille: 0),
              let rain = EnvironmentWeather(windXCentimetersPerSecond: 120, windZCentimetersPerSecond: 0,
                                            rainPermille: 1000, wetnessPermille: 900),
              let timeline = EnvironmentTransition(startMillisecondOfDay: 0, durationMilliseconds: 500,
                                                   from: dry, to: rain),
              let clear = SceneAtmosphereProfile.Endpoint(dayHazeColor: [0.6, 0.8, 1], nightHazeColor: .zero,
                                                         extinctionPerMeter: 0),
              let storm = SceneAtmosphereProfile.Endpoint(dayHazeColor: [0.25, 0.3, 0.35], nightHazeColor: .zero,
                                                         extinctionPerMeter: 0.065) else { throw RenderError.resources }
        let state = timeline.sample(elapsedMilliseconds: UInt64((tick - 1) * 1000 / 60))
        return (SceneAtmosphereProfile(clear: clear, storm: storm), state)
    }

    init(tick: Int, hit: WorldPosition, sector: WorldSectorManifest) throws {
        guard sector.contains(hit) else { throw RenderError.resources }
        let (profile, state) = try Self.stormSample(tick: tick)
        guard let air = profile.sample(state: state, outdoorExposure: 1, daylight: 1) else { throw RenderError.resources }
        atmosphere = air
        gripPermille = 1000 - state.weather.wetnessPermille / 2
    }
}

extension ContinuityRoute {
    func weather(tick: Int, position: WorldPosition, hit: WorldPosition, sector: WorldSectorManifest) async throws {
        let sample = try RouteWeather(tick: tick, hit: hit, sector: sector)
        func view(_ air: SceneAtmosphere) throws -> RenderSceneSnapshot {
            try scene(tick, position: position, origin: frameOrigin, cut: (12...20).contains(tick), atmosphere: air)
        }
        let air = sample.atmosphere
        let rendered = try await draw(view(air), display: window != nil, scheduled: true)
        let replay = try RouteWeather(tick: tick, hit: hit, sector: sector)
        guard sample == replay, try await draw(view(replay.atmosphere), display: false) == rendered,
              sample.gripPermille == 1000 - Int((air.wetness * 1000).rounded()) / 2 else { throw RenderError.resources }
        guard sample.canStopInLane == replay.canStopInLane,
              sample.canStopInLane == (tick <= 16) else { throw RenderError.badCommand("Lane stopping query") }
        if tick == 32 {
            guard sample.gripPermille == 550,
                  let dry = SceneAtmosphere(linearHazeColor: air.linearHazeColor,
                                            extinctionPerMeter: air.extinctionPerMeter, wetness: 0),
                  let clear = SceneAtmosphere(linearHazeColor: air.linearHazeColor,
                                              extinctionPerMeter: 0, wetness: air.wetness),
                  try await draw(view(dry), display: false) != rendered,
                  try await draw(view(clear), display: false) != rendered else { throw RenderError.badCommand("Weather controls") }
        }
        print("Weather tick", tick, "lane grip", sample.gripPermille)
    }
}
