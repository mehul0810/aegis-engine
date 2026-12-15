import AegisCore
import XCTest

final class EnvironmentClockTests: XCTestCase {
    func testSharedWeatherClockWrapsAndReplays() throws {
        let dry = try XCTUnwrap(EnvironmentWeather(windXCentimetersPerSecond: 0,
            windZCentimetersPerSecond: 0, rainPermille: 0, wetnessPermille: 0))
        let wet = try XCTUnwrap(EnvironmentWeather(windXCentimetersPerSecond: 600,
            windZCentimetersPerSecond: -200, rainPermille: 1000, wetnessPermille: 800))
        let clock = try XCTUnwrap(EnvironmentTransition(startMillisecondOfDay: 0,
            durationMilliseconds: 43200000, from: dry, to: wet))
        let states = (0...4).map { clock.sample(elapsedMilliseconds: UInt64($0) * 21600000) }
        XCTAssertEqual(states.map(\.daylightFraction), [0,0,1,0,0])
        XCTAssertEqual(states.compactMap { $0.tideOffsetMeters(amplitude: 2) }, [-2,2,-2,2,-2])
        XCTAssertNil(states[0].tideOffsetMeters(amplitude: .nan))
        XCTAssertEqual(states[1].weather.windXCentimetersPerSecond, 300)
        XCTAssertEqual(states[1].weather.rainPermille, 500)
        XCTAssertEqual(states[1].weather.wetnessPermille, 400)
        XCTAssertEqual(clock.sample(elapsedMilliseconds: 21600000), states[1])
        XCTAssertEqual(states[4].weather, wet)
    }
}
