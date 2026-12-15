import AegisCore
import AegisPhysics
import AVFoundation
import XCTest

/// Lab consumer owns the sound mix, water datum and wind response.
final class WeatherConsumerTests: XCTestCase {
    func testOptionalWeatherPresentationDoesNotChangeDrag() throws {
        let dry = try XCTUnwrap(EnvironmentWeather(windXCentimetersPerSecond: 0, windZCentimetersPerSecond: 0,
                                                   rainPermille: 0, wetnessPermille: 0))
        let rain = try XCTUnwrap(EnvironmentWeather(windXCentimetersPerSecond: 600, windZCentimetersPerSecond: 0,
                                                    rainPermille: 1000, wetnessPermille: 1000))
        let clock = try XCTUnwrap(EnvironmentTransition(startMillisecondOfDay: 43200000,
            durationMilliseconds: 1000, from: dry, to: rain))
        let aero = try XCTUnwrap(VehicleAerodynamics(dragArea: 1, downforceArea: 0.5, airDensity: 2))
        let clear = try XCTUnwrap(SceneAtmosphereProfile.Endpoint(dayHazeColor: [0.7,0.8,0.9],
            nightHazeColor: [0.1,0.12,0.2], extinctionPerMeter: 0.01))
        let storm = try XCTUnwrap(SceneAtmosphereProfile.Endpoint(dayHazeColor: [0.45,0.5,0.55],
            nightHazeColor: [0.06,0.08,0.12], extinctionPerMeter: 0.08))
        let profile = SceneAtmosphereProfile(clear: clear, storm: storm)
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1))
        let sound = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480))
        sound.frameLength = 480
        let output = try XCTUnwrap(sound.floatChannelData)[0]
        func replay(presentation: Bool) throws -> [SIMD3<Float>] {
            try [0, 500, 1000].enumerated().map { index, time in
                let state = clock.sample(elapsedMilliseconds: UInt64(time))
                let wind = SIMD3<Float>(Float(state.weather.windXCentimetersPerSecond), 0,
                                        Float(state.weather.windZCentimetersPerSecond)) / 100
                let impulse = try XCTUnwrap(aero.impulse(velocity: [10,0,0], wind: wind, up: [0,1,0], seconds: 0.01))
                XCTAssertEqual(impulse.x, [-1, -0.49, -0.16][index], accuracy: 0.00001)
                let surface = 5 + (try XCTUnwrap(state.tideOffsetMeters(amplitude: 1)))
                XCTAssertEqual(surface, 4 + Double(time) / 10800000, accuracy: 1e-9)
                if presentation {
                    let sky = try XCTUnwrap(profile.sample(state: state, outdoorExposure: 1, daylight: state.daylightFraction))
                    let gain = Float(state.weather.rainPermille) / 1000
                    for frame in 0..<480 { output[frame] = gain * (frame.isMultiple(of: 2) ? 0.125 : -0.125) }
                    XCTAssertEqual(output[479], -Float(index) / 16)
                    XCTAssertEqual(sky.wetness, Float(index) / 2)
                    let drift = wind * 0.5
                    XCTAssertEqual(drift.x, Float(index) * 1.5)
                }
                return impulse
            }
        }
        XCTAssertEqual(try replay(presentation: true), try replay(presentation: false))
    }
}
