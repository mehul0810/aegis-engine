import XCTest
@testable import AegisCore

final class SceneAtmosphereTests: XCTestCase {
    func testNeutralAndReferenceTransmittance() throws {
        XCTAssertEqual(SceneAtmosphere.neutral.transmittance(distanceMeters: 100), 1)
        let atmosphere = try XCTUnwrap(SceneAtmosphere(linearHazeColor: [0.4, 0.5, 0.6],
                                                        extinctionPerMeter: 0.01, wetness: 0.5))
        XCTAssertEqual(try XCTUnwrap(atmosphere.transmittance(distanceMeters: 100)), exp(-1), accuracy: 0.000_001)
        XCTAssertEqual(atmosphere.transmittance(distanceMeters: 0), 1)
        XCTAssertNil(atmosphere.transmittance(distanceMeters: -.infinity))
        XCTAssertNil(atmosphere.transmittance(distanceMeters: .nan))
        XCTAssertNil(atmosphere.transmittance(distanceMeters: -1))
    }

    func testSkylightIsOptionalAndBounded() {
        XCTAssertNil(SceneAtmosphere.neutral.skylight)
        for bad: Float in [.nan, .infinity, -0.01, 16.01] {
            XCTAssertNil(SceneAtmosphere.Skylight(zenith: [bad,0,0], ground: .zero))
            XCTAssertNil(SceneAtmosphere.Skylight(zenith: .zero, ground: [0,0,bad]))
        }
        XCTAssertNotNil(SceneAtmosphere.Skylight(zenith: [16,16,16], ground: .zero))
    }

    func testValidationRejectsInvalidInputs() throws {
        XCTAssertNil(SceneAtmosphere(linearHazeColor: [.nan, 0, 0], extinctionPerMeter: 0, wetness: 0))
        XCTAssertNil(SceneAtmosphere(linearHazeColor: .zero, extinctionPerMeter: .infinity, wetness: 0))
        XCTAssertNil(SceneAtmosphere(linearHazeColor: .zero, extinctionPerMeter: -0.1, wetness: 0))
        XCTAssertNil(SceneAtmosphere(linearHazeColor: .zero, extinctionPerMeter: 0, wetness: 1.1))
        XCTAssertNil(SceneAtmosphereProfile.Endpoint(dayHazeColor: [2, 0, 0], nightHazeColor: .zero,
                                                      extinctionPerMeter: 0))
    }

    func testWeatherDaylightAndShelterAreDeterministicAndIndependent() throws {
        let clear = try XCTUnwrap(SceneAtmosphereProfile.Endpoint(dayHazeColor: [1, 0.8, 0.6],
                                                                  nightHazeColor: [0.1, 0.2, 0.3],
                                                                  extinctionPerMeter: 0.01))
        let storm = try XCTUnwrap(SceneAtmosphereProfile.Endpoint(dayHazeColor: [0.4, 0.5, 0.6],
                                                                  nightHazeColor: [0.05, 0.1, 0.2],
                                                                  extinctionPerMeter: 0.05))
        let profile = SceneAtmosphereProfile(clear: clear, storm: storm)
        let dry = try XCTUnwrap(EnvironmentWeather(windXCentimetersPerSecond: 0, windZCentimetersPerSecond: 0,
                                                    rainPermille: 0, wetnessPermille: 1000))
        let rain = try XCTUnwrap(EnvironmentWeather(windXCentimetersPerSecond: 0, windZCentimetersPerSecond: 0,
                                                     rainPermille: 1000, wetnessPermille: 0))
        let transition = try XCTUnwrap(EnvironmentTransition(startMillisecondOfDay: 86_399_000,
                                                              durationMilliseconds: 2000, from: dry, to: rain))
        let middle = transition.sample(elapsedMilliseconds: 1000)
        let result = try XCTUnwrap(profile.sample(state: middle, outdoorExposure: 0.5, daylight: 1))
        XCTAssertEqual(middle.millisecondOfDay, 0)
        XCTAssertEqual(result.linearHazeColor.x, 0.7, accuracy: 0.000_001)
        XCTAssertEqual(result.extinctionPerMeter, 0.015, accuracy: 0.000_001)
        XCTAssertEqual(result.wetness, 0.25, accuracy: 0.000_001)
        XCTAssertEqual(profile.sample(state: middle, outdoorExposure: 0.5, daylight: 1), result)
        let sheltered = try XCTUnwrap(profile.sample(state: middle, outdoorExposure: 0, daylight: 0))
        XCTAssertEqual(sheltered.extinctionPerMeter, 0)
        XCTAssertEqual(sheltered.wetness, 0)
        XCTAssertEqual(sheltered.transmittance(distanceMeters: 500), 1)
        let night = try XCTUnwrap(profile.sample(state: middle, outdoorExposure: 1, daylight: 0))
        XCTAssertEqual(night.linearHazeColor.x, 0.075, accuracy: 0.000_001)
        XCTAssertNil(profile.sample(state: middle, outdoorExposure: .nan, daylight: 0))
        XCTAssertNil(profile.sample(state: middle, outdoorExposure: 1, daylight: .infinity))
        let start = try XCTUnwrap(profile.sample(state: transition.sample(elapsedMilliseconds: 0), outdoorExposure: 1, daylight: 1))
        let end = try XCTUnwrap(profile.sample(state: transition.sample(elapsedMilliseconds: 2000), outdoorExposure: 1, daylight: 1))
        XCTAssertEqual(start.wetness, 1)
        XCTAssertEqual(end.wetness, 0)
        XCTAssertLessThan(try XCTUnwrap(end.transmittance(distanceMeters: 100)),
                          try XCTUnwrap(start.transmittance(distanceMeters: 100)))
    }
}
