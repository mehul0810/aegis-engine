import AegisCore
import AegisMetal
import CryptoKit
import Foundation

extension RoomRoute {
    func shelter() async throws {
        let room = try Self.interior(false)
        let (profile, state) = try RouteWeather.stormSample(tick: 32)
        guard state.weather.rainPermille == 1000, state.weather.wetnessPermille == 900,
              let config = SceneAtmosphereExposure.Configuration(exposureTimeConstantSeconds: 0.5,
                  wettingRatePerSecond: 2, dryingRatePerSecond: 0.5) else { throw RenderError.resources }
        let distances: [Float] = [7, 1, 1, 7, 1, 7]
        var reference: [Data] = []
        for replay in [false, true] {
            var history = SceneAtmosphereExposure(configuration: config)
            var samples: [SceneAtmosphereExposure.Sample] = []
            for (index, z) in distances.enumerated() {
                let enclosed = room.bounds.contains([0, z])
                guard let sample = history.advance(profile: profile, state: state, outdoorExposure: 1,
                    daylight: 1, enclosed: enclosed, elapsedSeconds: 0.5, cut: index == 0 || index >= 4),
                    sample.rainIntensity == (z == 1 ? 0 : 1) else { throw RenderError.resources }
                samples.append(sample)
                let air = sample.atmosphere
                let frame = try await draw(scene(distance: Double(z), atmosphere: air), display: !replay)
                if replay {
                    guard frame == reference[index] else { throw RenderError.badCommand("Shelter replay") }
                } else {
                    reference.append(frame)
                }
                if index == 0 && !replay {
                    guard let dry = SceneAtmosphere(linearHazeColor: air.linearHazeColor,
                        extinctionPerMeter: air.extinctionPerMeter, wetness: 0),
                        let clear = SceneAtmosphere(linearHazeColor: air.linearHazeColor,
                        extinctionPerMeter: 0, wetness: air.wetness),
                        try await draw(scene(atmosphere: dry)) != frame,
                        try await draw(scene(atmosphere: clear)) != frame else { throw RenderError.badCommand("Room weather controls") }
                }
            }
            let wet = samples.map { $0.atmosphere.wetness }
            let haze = samples.map { $0.atmosphere.extinctionPerMeter }
            guard wet[0] > wet[1], wet[1] > wet[2], wet[3] > wet[2], wet[4] == 0,
                  haze[0] > haze[1], haze[1] > haze[2], haze[3] > haze[2], haze[4] == 0,
                  samples[0] == samples[5], reference[0] == reference[5], reference[1] != reference[2]
            else { throw RenderError.badCommand("Room exposure history") }
            if replay { print("Shelter replay matched", wet, haze, SHA256.hash(data: reference[0])) }
        }
    }
}
