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

    func testIrregularFrameSubdivisionsMatchFixedStepTraceAndUnderfedControl() throws {
        let step = 1.0 / 16.0
        let configuration = try XCTUnwrap(FixedStepClock.Configuration(
            stepIntervalSeconds: step,
            maximumElapsedPerAdvance: 0.25,
            maximumStepsPerAdvance: 4
        ))
        let frameDeltas: [Double] = [1.0 / 32.0, 3.0 / 64.0, 1.0 / 64.0, 1.0 / 8.0, 3.0 / 32.0]
        let expectedSteps = [0, 1, 0, 2, 2]
        let expectedAlpha = [0.5, 0.25, 0.5, 0.5, 0.0]

        // An independent fixed-tick baseline: five intervals total exactly 5/16 seconds.
        var baseline = FixedStepClock(configuration: configuration)
        var baselineSteps = 0
        for _ in 0..<5 {
            baselineSteps += baseline.advance(elapsedSeconds: step).fixedSteps
        }
        XCTAssertEqual(baselineSteps, 5)
        XCTAssertEqual(baseline.interpolationAlpha, 0, accuracy: 0.000_001)

        var subdivided = FixedStepClock(configuration: configuration)
        var observedSteps: [Int] = []
        for (index, delta) in frameDeltas.enumerated() {
            let advance = subdivided.advance(elapsedSeconds: delta)
            XCTAssertEqual(advance.status, .advanced)
            XCTAssertEqual(advance.frameClampDroppedSeconds, 0)
            XCTAssertEqual(advance.stepLimitDroppedSeconds, 0)
            observedSteps.append(advance.fixedSteps)
            XCTAssertEqual(advance.interpolationAlpha, expectedAlpha[index], accuracy: 0.000_001)
        }
        XCTAssertEqual(observedSteps, expectedSteps)
        XCTAssertEqual(observedSteps.reduce(0, +), baselineSteps)

        // Negative control: omitting the final frame leaves only 3.5 intervals of elapsed time.
        var underfed = FixedStepClock(configuration: configuration)
        var underfedSteps = 0
        for delta in frameDeltas.dropLast() {
            underfedSteps += underfed.advance(elapsedSeconds: delta).fixedSteps
        }
        XCTAssertEqual(underfedSteps, 3)
        XCTAssertEqual(underfed.interpolationAlpha, 0.5, accuracy: 0.000_001)
        XCTAssertNotEqual(underfedSteps, baselineSteps)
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
