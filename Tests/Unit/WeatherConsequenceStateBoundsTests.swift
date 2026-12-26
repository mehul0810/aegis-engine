import AegisCore
import XCTest

final class WeatherConsequenceStateBoundsTests: XCTestCase {
    func testSteadyRainDoesNotOscillateAcrossEquilibrium() throws {
        let start = try XCTUnwrap(WeatherConsequenceState(rainIntensity: 0, fogDensity: 0,
            windSpeedMPS: 2, puddleWetness: 0.49))
        let wet = start.stepped(deltaSeconds: 1, targetRain: 0.5, targetFog: 0.2, targetWindMPS: 5)
        XCTAssertEqual(wet.puddleWetness, 0.5)
        XCTAssertEqual(wet.stepped(deltaSeconds: 1, targetRain: 0.5, targetFog: 0.2, targetWindMPS: 5), wet)
        let dry = wet.stepped(deltaSeconds: 1_000, targetRain: 0.25, targetFog: 0.2, targetWindMPS: 5)
        XCTAssertEqual(dry.puddleWetness, 0.25)
        XCTAssertEqual(dry.stepped(deltaSeconds: 1, targetRain: 0.25, targetFog: 0.2, targetWindMPS: 5), dry)
    }

    func testInvalidWeatherUpdateRetainsStateAndExtremeFiniteInputsRemainBounded() {
        let first = WeatherConsequenceState.clear
        for bad in [Float.nan, .infinity, -.infinity] {
            XCTAssertEqual(first.stepped(deltaSeconds: bad, targetRain: 1, targetFog: 0, targetWindMPS: 1), first)
            XCTAssertEqual(first.stepped(deltaSeconds: 1, targetRain: bad, targetFog: 0, targetWindMPS: 1), first)
            XCTAssertEqual(first.stepped(deltaSeconds: 1, targetRain: 1, targetFog: bad, targetWindMPS: 1), first)
            XCTAssertEqual(first.stepped(deltaSeconds: 1, targetRain: 1, targetFog: 0, targetWindMPS: bad), first)
        }
        let soaked = first.stepped(deltaSeconds: .greatestFiniteMagnitude, targetRain: 1, targetFog: 0, targetWindMPS: 0)
        XCTAssertEqual(soaked.puddleWetness, 1)
        let dry = soaked.stepped(deltaSeconds: .greatestFiniteMagnitude, targetRain: 0, targetFog: 0,
                                targetWindMPS: .greatestFiniteMagnitude)
        XCTAssertEqual(dry.puddleWetness, 0)
        XCTAssertEqual(dry.tyreGripMultiplier, 1)
        XCTAssertTrue(dry.fogExtinctionPerMeter.isFinite)
        XCTAssertTrue(dry.rainAudioGain.isFinite)
    }
}
