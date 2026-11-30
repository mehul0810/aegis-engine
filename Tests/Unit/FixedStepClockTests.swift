import XCTest
@testable import AegisCore

final class FixedStepClockTests: XCTestCase {
    func testGameSelectedStepAndInterpolation() throws {
        let configuration = try XCTUnwrap(FixedStepClock.Configuration(
            stepIntervalSeconds: 0.02,
            maximumElapsedPerAdvance: 0.10,
            maximumStepsPerAdvance: 5
        ))
        var clock = FixedStepClock(configuration: configuration)

        let first = clock.advance(elapsedSeconds: 0.01)
        XCTAssertEqual(first.status, .advanced)
        XCTAssertEqual(first.fixedSteps, 0)
        XCTAssertEqual(first.interpolationAlpha, 0.5, accuracy: 0.000_001)

        let second = clock.advance(elapsedSeconds: 0.01)
        XCTAssertEqual(second.fixedSteps, 1)
        XCTAssertEqual(second.interpolationAlpha, 0, accuracy: 0.000_001)
    }

    func testElapsedClampReportsDroppedTimeAndKeepsFraction() throws {
        let configuration = try XCTUnwrap(FixedStepClock.Configuration(
            stepIntervalSeconds: 0.1,
            maximumElapsedPerAdvance: 0.25,
            maximumStepsPerAdvance: 3
        ))
        var clock = FixedStepClock(configuration: configuration)

        let advance = clock.advance(elapsedSeconds: 0.5)

        XCTAssertEqual(advance.fixedSteps, 2)
        XCTAssertEqual(advance.frameClampDroppedSeconds, 0.25, accuracy: 0.000_001)
        XCTAssertEqual(advance.stepLimitDroppedSeconds, 0, accuracy: 0.000_001)
        XCTAssertEqual(advance.interpolationAlpha, 0.5, accuracy: 0.000_001)
    }

    func testPerAdvanceWorkLimitReportsDiscardedWholeSteps() throws {
        let configuration = try XCTUnwrap(FixedStepClock.Configuration(
            stepIntervalSeconds: 0.125,
            maximumElapsedPerAdvance: 0.75,
            maximumStepsPerAdvance: 2
        ))
        var clock = FixedStepClock(configuration: configuration)

        let advance = clock.advance(elapsedSeconds: 0.75)

        XCTAssertEqual(advance.fixedSteps, 2)
        XCTAssertEqual(advance.frameClampDroppedSeconds, 0, accuracy: 0.000_001)
        XCTAssertEqual(advance.stepLimitDroppedSeconds, 0.5, accuracy: 0.000_001)
        XCTAssertEqual(advance.interpolationAlpha, 0, accuracy: 0.000_001)
    }

    func testInvalidElapsedLeavesAccumulatorUnchanged() throws {
        let configuration = try XCTUnwrap(FixedStepClock.Configuration(
            stepIntervalSeconds: 0.1,
            maximumElapsedPerAdvance: 0.25,
            maximumStepsPerAdvance: 3
        ))
        var clock = FixedStepClock(configuration: configuration)
        _ = clock.advance(elapsedSeconds: 0.05)

        for elapsed in [-0.01, .nan, .infinity, -.infinity] {
            let advance = clock.advance(elapsedSeconds: elapsed)
            XCTAssertEqual(advance.status, .invalidElapsed)
            XCTAssertEqual(advance.fixedSteps, 0)
            XCTAssertEqual(advance.interpolationAlpha, 0.5, accuracy: 0.000_001)
        }
    }

    func testInvalidConfigurationIsRejected() {
        XCTAssertNil(FixedStepClock.Configuration(
            stepIntervalSeconds: 0,
            maximumElapsedPerAdvance: 0.1,
            maximumStepsPerAdvance: 1
        ))
        XCTAssertNil(FixedStepClock.Configuration(
            stepIntervalSeconds: .nan,
            maximumElapsedPerAdvance: 0.1,
            maximumStepsPerAdvance: 1
        ))
        XCTAssertNil(FixedStepClock.Configuration(
            stepIntervalSeconds: 0.1,
            maximumElapsedPerAdvance: .infinity,
            maximumStepsPerAdvance: 1
        ))
        XCTAssertNil(FixedStepClock.Configuration(
            stepIntervalSeconds: 0.1,
            maximumElapsedPerAdvance: 0.1,
            maximumStepsPerAdvance: 0
        ))
    }

    func testAccumulatorOverflowIsReportedWithoutCorruptingState() throws {
        let configuration = try XCTUnwrap(FixedStepClock.Configuration(
            stepIntervalSeconds: 1e308,
            maximumElapsedPerAdvance: Double.greatestFiniteMagnitude,
            maximumStepsPerAdvance: 1
        ))
        var clock = FixedStepClock(configuration: configuration)
        _ = clock.advance(elapsedSeconds: 8e307)

        let advance = clock.advance(elapsedSeconds: Double.greatestFiniteMagnitude)

        XCTAssertEqual(advance.status, .accumulatorOverflow)
        XCTAssertEqual(advance.fixedSteps, 0)
        XCTAssertEqual(advance.frameClampDroppedSeconds, 0)
        XCTAssertEqual(advance.accumulatorOverflowDroppedSeconds, Double.greatestFiniteMagnitude)
        XCTAssertEqual(advance.interpolationAlpha, 0.8, accuracy: 0.000_001)
    }

    func testResetClearsAccumulatedFraction() throws {
        let configuration = try XCTUnwrap(FixedStepClock.Configuration(
            stepIntervalSeconds: 0.1,
            maximumElapsedPerAdvance: 0.25,
            maximumStepsPerAdvance: 3
        ))
        var clock = FixedStepClock(configuration: configuration)
        _ = clock.advance(elapsedSeconds: 0.05)
        clock.reset()

        XCTAssertEqual(clock.interpolationAlpha, 0)
        XCTAssertEqual(clock.advance(elapsedSeconds: 0).fixedSteps, 0)
    }
}
