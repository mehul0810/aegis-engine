import XCTest
import AegisCore

final class EnvironmentTransitionTests: XCTestCase {
    private func weather(_ x: Int, _ z: Int, _ rain: Int, _ wetness: Int) throws -> EnvironmentWeather {
        try XCTUnwrap(EnvironmentWeather(windXCentimetersPerSecond: x, windZCentimetersPerSecond: z,
                                         rainPermille: rain, wetnessPermille: wetness))
    }

    func testClearingAcrossMidnightAndSeekingBack() throws {
        let storm = try weather(501, -502, 1000, 900)
        let clearing = try weather(-500, 501, 0, 700)
        let transition = try XCTUnwrap(EnvironmentTransition(startMillisecondOfDay: 86_399_500,
                                                              durationMilliseconds: 1000, from: storm, to: clearing))
        XCTAssertEqual(EnvironmentState.version, 1)
        let settled = transition.sample(elapsedMilliseconds: 1500)
        XCTAssertEqual(settled.millisecondOfDay, 1000)
        XCTAssertEqual(settled.weather, clearing)
        let halfway = transition.sample(elapsedMilliseconds: 500)
        XCTAssertEqual(halfway.millisecondOfDay, 0)
        XCTAssertEqual(halfway.weather, try weather(1, -1, 500, 800))
        XCTAssertEqual(transition.sample(elapsedMilliseconds: 1000).weather, clearing)
        let initial = transition.sample(elapsedMilliseconds: 0)
        XCTAssertEqual(initial.millisecondOfDay, 86_399_500)
        XCTAssertEqual(initial.weather, storm)
    }

    func testReplayAcrossFrameGroupingsUsesAcceptedSimulationSteps() throws {
        let clockPolicy = try XCTUnwrap(FixedStepClock.Configuration(stepIntervalSeconds: 0.125,
            maximumElapsedPerAdvance: 0.5, maximumStepsPerAdvance: 4))
        let transition = try XCTUnwrap(EnvironmentTransition(startMillisecondOfDay: 123, durationMilliseconds: 500,
            from: weather(0, 0, 0, 0), to: weather(1000, -1000, 1000, 1000)))

        func replay(_ frames: [Double]) -> [EnvironmentState] {
            var clock = FixedStepClock(configuration: clockPolicy)
            var elapsed: UInt64 = 0
            var states: [EnvironmentState] = []
            for frame in frames {
                for _ in 0..<clock.advance(elapsedSeconds: frame).fixedSteps {
                    elapsed += 125
                    states.append(transition.sample(elapsedMilliseconds: elapsed))
                }
            }
            return states
        }
        let states = replay([0.0625, 0.0625, 0.125, 0.25])
        XCTAssertEqual(states.map(\.millisecondOfDay), [248, 373, 498, 623])
        XCTAssertEqual(states.map(\.weather.rainPermille), [250, 500, 750, 1000])
        XCTAssertEqual(states, replay([0.5]))
        XCTAssertEqual(states, replay([10])) // Excess wall time is dropped by the clock.
    }

    func testDefaultClockCompletesASecondWithoutPerTickRounding() throws {
        var clock = FixedStepClock()
        let transition = try XCTUnwrap(EnvironmentTransition(startMillisecondOfDay: 0, durationMilliseconds: 1000,
            from: weather(0, 0, 0, 0), to: weather(0, 0, 1000, 500)))
        var acceptedTicks: UInt64 = 0
        for _ in 0..<60 {
            acceptedTicks += UInt64(clock.advance(elapsedSeconds: clock.configuration.stepIntervalSeconds).fixedSteps)
        }
        let elapsedMilliseconds = acceptedTicks * 1000 / 60
        let state = transition.sample(elapsedMilliseconds: elapsedMilliseconds)
        XCTAssertEqual(state.millisecondOfDay, 1000)
        XCTAssertEqual(state.weather, try weather(0, 0, 1000, 500))
    }

    func testLargestInputsAndDayWrap() throws {
        let day = EnvironmentTransition.millisecondsPerDay
        let from = try weather(-10_000, 10_000, 0, 1000)
        let to = try weather(10_000, -10_000, 1000, 0)
        let transition = try XCTUnwrap(EnvironmentTransition(startMillisecondOfDay: day - 1,
            durationMilliseconds: day, from: from, to: to))
        XCTAssertEqual(transition.sample(elapsedMilliseconds: UInt64(day - 1)).weather,
                       try weather(9999, -9999, 999, 1))
        XCTAssertEqual(transition.sample(elapsedMilliseconds: UInt64(day)).millisecondOfDay, day - 1)
        let distant = transition.sample(elapsedMilliseconds: .max)
        XCTAssertEqual(distant.weather, to)
        XCTAssertEqual(distant.millisecondOfDay, Int(UInt64.max % UInt64(day)) - 1)
    }

    func testRejectsInvalidInputsBeforeSampling() throws {
        for (x, z, rain, wetness) in [(Int.min, 0, 0, 0), (10_001, 0, 0, 0), (0, -10_001, 0, 0),
                                      (0, Int.max, 0, 0), (0, 0, -1, 0), (0, 0, 1001, 0),
                                      (0, 0, 0, -1), (0, 0, 0, 1001)] {
            XCTAssertNil(EnvironmentWeather(windXCentimetersPerSecond: x, windZCentimetersPerSecond: z,
                                            rainPermille: rain, wetnessPermille: wetness))
        }
        let calm = try weather(0, 0, 0, 0)
        for (start, duration) in [(-1, 1), (86_400_000, 1), (0, 0), (0, -1), (0, 86_400_001)] {
            XCTAssertNil(EnvironmentTransition(startMillisecondOfDay: start, durationMilliseconds: duration,
                                              from: calm, to: calm))
        }
        XCTAssertNotNil(EnvironmentTransition(startMillisecondOfDay: 0, durationMilliseconds: 1, from: calm, to: calm))
    }
}
