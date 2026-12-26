import AegisCore
import XCTest

final class CharacterSurfaceTests: XCTestCase {
    private let storm = WeatherConsequenceState(
        rainIntensity: 1, fogDensity: 0.2, windSpeedMPS: 3, puddleWetness: 0.9)!

    func testRatesSurviveCadenceChangesAndShelter() {
        func sample(_ hz: Int) -> CharacterSurfaceState {
            var state = CharacterSurfaceState()
            for _ in 0..<(3*hz) {
                XCTAssertTrue(state.advance(weather: storm, shelter: 0, exertion: 0.75,
                                            soilContact: 0.24, seconds: 1/Float(hz)))
            }
            return state
        }
        var state = sample(60)
        let coarse = sample(24)
        for channel in [\CharacterSurfaceState.rain, \.sweat, \.soil, \.fabric] {
            let value = state[keyPath: channel]
            XCTAssertGreaterThan(value, 0)
            XCTAssertEqual(value, coarse[keyPath: channel], accuracy: 0.00001)
        }
        let wet = state
        for _ in 0..<600 {
            XCTAssertTrue(state.advance(weather: storm, shelter: 1, exertion: 0, soilContact: 0, seconds: 1/60))
        }
        XCTAssertLessThan(state.rain, wet.rain*0.2)
        XCTAssertLessThan(state.sweat, wet.sweat*0.5)
        XCTAssertGreaterThan(state.fabric, state.rain)
        XCTAssertEqual(state.soil, wet.soil)
        for _ in 0..<300 {
            XCTAssertTrue(state.advance(weather: storm, shelter: 0, exertion: 0, soilContact: 0, seconds: 1/60))
        }
        XCTAssertLessThan(state.soil, wet.soil*0.3)
    }

    func testInvalidStepIsAtomicAndRecovers() {
        var state = CharacterSurfaceState()
        XCTAssertTrue(state.advance(weather: storm, shelter: 0.25, exertion: 1, soilContact: 1, seconds: 0.1))
        let last = state
        for bad: Float in [.nan, .infinity, -0.1, 1.1] {
            XCTAssertFalse(state.advance(weather: storm, shelter: bad, exertion: 1, soilContact: 1, seconds: 0.1))
            XCTAssertFalse(state.advance(weather: storm, shelter: 0, exertion: bad, soilContact: 1, seconds: 0.1))
            XCTAssertFalse(state.advance(weather: storm, shelter: 0, exertion: 1, soilContact: bad, seconds: 0.1))
            XCTAssertFalse(state.advance(weather: storm, shelter: 0, exertion: 1, soilContact: 1, seconds: bad))
        }
        XCTAssertEqual(state, last)
        XCTAssertTrue(state.advance(weather: .clear, shelter: 1, exertion: 0, soilContact: 0, seconds: 0.1))
        XCTAssertLessThan(state.fabric, last.fabric)
    }
}
