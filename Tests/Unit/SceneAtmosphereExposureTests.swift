import XCTest
@testable import AegisCore

final class SceneAtmosphereExposureTests: XCTestCase {
    private func fixtures() throws -> (SceneAtmosphereProfile, EnvironmentState, EnvironmentState) {
        let a = try XCTUnwrap(SceneAtmosphereProfile.Endpoint(dayHazeColor: [1, 1, 1],
                                                               nightHazeColor: [0.1, 0.1, 0.1], extinctionPerMeter: 0.01))
        let b = try XCTUnwrap(SceneAtmosphereProfile.Endpoint(dayHazeColor: [0.5, 0.5, 0.5],
                                                               nightHazeColor: [0.05, 0.05, 0.05], extinctionPerMeter: 0.1))
        let dry = try XCTUnwrap(EnvironmentWeather(windXCentimetersPerSecond: 0, windZCentimetersPerSecond: 0,
                                                    rainPermille: 0, wetnessPermille: 0))
        let rain = try XCTUnwrap(EnvironmentWeather(windXCentimetersPerSecond: 0, windZCentimetersPerSecond: 0,
                                                     rainPermille: 1000, wetnessPermille: 1000))
        let transition = try XCTUnwrap(EnvironmentTransition(startMillisecondOfDay: 0, durationMilliseconds: 1000,
                                                              from: dry, to: rain))
        return (SceneAtmosphereProfile(clear: a, storm: b), transition.sample(elapsedMilliseconds: 0),
                transition.sample(elapsedMilliseconds: 1000))
    }

    private func configuration(drying: Double = 0.1) throws -> SceneAtmosphereExposure.Configuration {
        try XCTUnwrap(.init(exposureTimeConstantSeconds: 2, wettingRatePerSecond: 0.4, dryingRatePerSecond: drying))
    }

    func testSubdivisionAndReplayForConstantInputs() throws {
        let (profile, dry, rain) = try fixtures()
        var full = SceneAtmosphereExposure(configuration: try configuration())
        var split = full
        let initial = try XCTUnwrap(full.advance(profile: profile, state: dry, outdoorExposure: 0,
                                                  daylight: 1, enclosed: true, elapsedSeconds: 0))
        XCTAssertEqual(split.advance(profile: profile, state: dry, outdoorExposure: 0,
                                      daylight: 1, enclosed: true, elapsedSeconds: 0), initial)
        let result = try XCTUnwrap(full.advance(profile: profile, state: rain, outdoorExposure: 1,
                                                 daylight: 1, enclosed: false, elapsedSeconds: 4))
        var replay = initial
        for _ in 0..<4 {
            replay = try XCTUnwrap(split.advance(profile: profile, state: rain, outdoorExposure: 1,
                                                  daylight: 1, enclosed: false, elapsedSeconds: 1))
        }
        XCTAssertEqual(replay.smoothedOutdoorExposure, result.smoothedOutdoorExposure, accuracy: 0.000001)
        XCTAssertEqual(replay.atmosphere.wetness, result.atmosphere.wetness, accuracy: 0.000001)
        XCTAssertEqual(replay.rainIntensity, 1)
        XCTAssertEqual(replay.atmosphere.linearHazeColor, result.atmosphere.linearHazeColor)
    }

    func testShelterIndoorsDryingAndCutReset() throws {
        let (profile, _, rain) = try fixtures()
        var camera = SceneAtmosphereExposure(configuration: try configuration())
        let outside = try XCTUnwrap(camera.advance(profile: profile, state: rain, outdoorExposure: 1,
                                                    daylight: 1, enclosed: false, elapsedSeconds: 0))
        XCTAssertEqual(outside.atmosphere.wetness, 1)
        let sheltered = try XCTUnwrap(camera.advance(profile: profile, state: rain, outdoorExposure: 0.25,
                                                      daylight: 0, enclosed: false, elapsedSeconds: 1))
        XCTAssertEqual(sheltered.rainIntensity, 0.25)
        XCTAssertLessThan(sheltered.smoothedOutdoorExposure, 1)
        XCTAssertGreaterThan(sheltered.smoothedOutdoorExposure, 0.25)
        XCTAssertLessThan(sheltered.atmosphere.linearHazeColor.x, outside.atmosphere.linearHazeColor.x)
        let indoor = try XCTUnwrap(camera.advance(profile: profile, state: rain, outdoorExposure: 1,
                                                   daylight: 0, enclosed: true, elapsedSeconds: 1))
        XCTAssertEqual(indoor.rainIntensity, 0)
        XCTAssertGreaterThan(indoor.atmosphere.wetness, 0)
        XCTAssertLessThan(indoor.atmosphere.wetness, sheltered.atmosphere.wetness)
        let cut = try XCTUnwrap(camera.advance(profile: profile, state: rain, outdoorExposure: 1,
                                                daylight: 0, enclosed: true, elapsedSeconds: 30, cut: true))
        XCTAssertEqual(cut.smoothedOutdoorExposure, 0)
        XCTAssertEqual(cut.rainIntensity, 0)
        XCTAssertEqual(cut.atmosphere.extinctionPerMeter, 0)
        XCTAssertEqual(cut.atmosphere.wetness, 0)
        let exit = try XCTUnwrap(camera.advance(profile: profile, state: rain, outdoorExposure: 1,
                                                 daylight: 1, enclosed: false, elapsedSeconds: 0, cut: true))
        XCTAssertEqual(exit.smoothedOutdoorExposure, 1)
        XCTAssertEqual(exit.atmosphere.wetness, 1)
    }

    func testDryingCanBeDisabledAndInvalidInputsPreserveState() throws {
        let (profile, _, rain) = try fixtures()
        XCTAssertNil(SceneAtmosphereExposure.Configuration(exposureTimeConstantSeconds: 0,
                                                            wettingRatePerSecond: 1, dryingRatePerSecond: 1))
        XCTAssertNil(SceneAtmosphereExposure.Configuration(exposureTimeConstantSeconds: 1,
                                                            wettingRatePerSecond: .nan, dryingRatePerSecond: 1))
        var camera = SceneAtmosphereExposure(configuration: try configuration(drying: 0))
        _ = try XCTUnwrap(camera.advance(profile: profile, state: rain, outdoorExposure: 1,
                                         daylight: 1, enclosed: false, elapsedSeconds: 0))
        var witness = camera
        XCTAssertNil(camera.advance(profile: profile, state: rain, outdoorExposure: .nan,
                                     daylight: 1, enclosed: false, elapsedSeconds: 1))
        XCTAssertNil(camera.advance(profile: profile, state: rain, outdoorExposure: 1,
                                     daylight: .infinity, enclosed: false, elapsedSeconds: 1))
        XCTAssertNil(camera.advance(profile: profile, state: rain, outdoorExposure: 1,
                                     daylight: 1, enclosed: false, elapsedSeconds: 61, cut: true))
        let actual = try XCTUnwrap(camera.advance(profile: profile, state: rain, outdoorExposure: 0,
                                                    daylight: 1, enclosed: true, elapsedSeconds: 10))
        let expected = try XCTUnwrap(witness.advance(profile: profile, state: rain, outdoorExposure: 0,
                                                      daylight: 1, enclosed: true, elapsedSeconds: 10))
        XCTAssertEqual(actual, expected)
        XCTAssertEqual(actual.atmosphere.wetness, 1)
        XCTAssertEqual(actual.rainIntensity, 0)
    }
}
