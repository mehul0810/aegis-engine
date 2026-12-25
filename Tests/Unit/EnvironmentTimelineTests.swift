import AegisCore
import XCTest

final class EnvironmentTimelineTests: XCTestCase {
    private func weather(_ rain: Int, _ wind: Int = 0) throws -> EnvironmentWeather {
        try XCTUnwrap(EnvironmentWeather(windXCentimetersPerSecond: wind,
            windZCentimetersPerSecond: -wind, rainPermille: rain, wetnessPermille: rain / 2))
    }

    func testLegsHoldAndRepeatDoNotResetDayClock() throws {
        let dry = try weather(0), storm = try weather(1000, 1000)
        let legs = try [XCTUnwrap(EnvironmentTimeline.Leg(durationMilliseconds: 1000, target: storm)),
                        XCTUnwrap(EnvironmentTimeline.Leg(durationMilliseconds: 1000, target: dry))]
        let repeating = try XCTUnwrap(EnvironmentTimeline(revision: 7, startMillisecondOfDay: 86_399_500,
            initial: dry, legs: legs, ending: .repeatWeather))
        let before = repeating.frame(elapsedMilliseconds: 500)
        XCTAssertEqual(before.state.weather.rainPermille, 500)
        XCTAssertEqual(before.state.millisecondOfDay, 0)
        XCTAssertEqual(before.windMetersPerSecond, [5, 0, -5])
        XCTAssertEqual(before.rainFraction, 0.5)
        XCTAssertEqual(before.wetnessFraction, 0.25)
        XCTAssertEqual(repeating.frame(elapsedMilliseconds: 1000).state.weather, storm)
        XCTAssertEqual(repeating.frame(elapsedMilliseconds: 1500).state.weather.rainPermille, 500)
        XCTAssertEqual(repeating.frame(elapsedMilliseconds: 2000).state.weather, dry)
        let replay = repeating.frame(elapsedMilliseconds: 2500)
        XCTAssertEqual(replay.state.weather, before.state.weather)
        XCTAssertEqual(replay.state.millisecondOfDay, 2000)
        XCTAssertEqual(repeating.frame(elapsedMilliseconds: .max), repeating.frame(elapsedMilliseconds: .max))
        XCTAssertEqual(repeating.durationMilliseconds, 2000)

        let holding = try XCTUnwrap(EnvironmentTimeline(revision: 8, startMillisecondOfDay: 0,
            initial: dry, legs: Array(legs.prefix(1)), ending: .hold))
        XCTAssertEqual(holding.frame(elapsedMilliseconds: .max).state.weather, storm)
        XCTAssertNil(EnvironmentTimeline(revision: 8, startMillisecondOfDay: 0,
            initial: dry, legs: Array(legs.prefix(1)), ending: .repeatWeather))
        XCTAssertNil(EnvironmentTimeline(revision: 0, startMillisecondOfDay: 0,
            initial: dry, legs: legs, ending: .hold))
        XCTAssertNil(EnvironmentTimeline(revision: 1, startMillisecondOfDay: 0,
            initial: dry, legs: Array(repeating: legs[0], count: 33), ending: .hold))
    }

    func testSharedFrameFeedsWetnessWaterAndExistingPresentation() throws {
        let dry = try weather(0), storm = try weather(1000, 1000)
        let transition = try XCTUnwrap(EnvironmentTransition(startMillisecondOfDay: 43_200_000,
            durationMilliseconds: 1000, from: dry, to: storm))
        let timeline = try XCTUnwrap(EnvironmentTimeline(revision: 1, startMillisecondOfDay: 43_200_000,
            initial: dry, legs: [XCTUnwrap(EnvironmentTimeline.Leg(durationMilliseconds: 1000, target: storm))],
            ending: .hold))
        let point = try XCTUnwrap(WorldPosition(meters: .zero))
        let water = try XCTUnwrap(WaterSurface(center: point, halfExtent: [5, 5], depth: 5,
            tideAmplitude: 1, flow: [1, 0], waves: []))
        let rates = try XCTUnwrap(SceneAtmosphereExposure.Configuration(exposureTimeConstantSeconds: 1,
            wettingRatePerSecond: 1, dryingRatePerSecond: 0.1))
        let clear = try XCTUnwrap(SceneAtmosphereProfile.Endpoint(dayHazeColor: [0.5,0.6,0.7],
            nightHazeColor: [0.1,0.2,0.3], extinctionPerMeter: 0.01))
        let overcast = try XCTUnwrap(SceneAtmosphereProfile.Endpoint(dayHazeColor: [0.3,0.4,0.5],
            nightHazeColor: [0.01,0.02,0.03], extinctionPerMeter: 0.1))
        let profile = SceneAtmosphereProfile(clear: clear, storm: overcast)
        var receiver = try XCTUnwrap(SurfaceMoisture(configuration: rates, initialWetness: 0))
        var view = SceneWeatherView(configuration: rates)
        for tick: UInt64 in [0, 500, 1000, .max] {
            let frame = timeline.frame(elapsedMilliseconds: tick)
            XCTAssertEqual(frame, transition.frame(elapsedMilliseconds: tick))
            XCTAssertEqual(water.sample(at: point, frame: frame),
                           water.sample(at: point, clock: transition, elapsedMilliseconds: tick))
            XCTAssertTrue(receiver.advance(frame: frame, exposure: 1, seconds: 0.5))
            let shown = try XCTUnwrap(view.advance(profile: profile, frame: frame, outdoorExposure: 1,
                enclosed: false, elapsedSeconds: 0.5, grantedStreaks: 0, curtain: nil, surface: receiver))
            XCTAssertEqual(shown.rainIntensity, Float(frame.rainFraction))
            XCTAssertEqual(shown.atmosphere.wetness, Float(receiver.wetness))
            XCTAssertNil(shown.rain)
        }
    }
}
