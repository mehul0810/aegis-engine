import AegisCore
@testable import AegisPlatform
import XCTest

@MainActor
final class NativeControllerFeedbackTests: XCTestCase {
    private enum Failure: Error { case refused }

    private final class Driver: ControllerPulseDriver {
        var startCount = 0
        var stopCount = 0
        var played: [Float] = []
        var refuse = false
        let invalidation: NativeControllerFeedback.Invalidation
        init(_ invalidation: @escaping NativeControllerFeedback.Invalidation) { self.invalidation = invalidation }
        func start() throws { startCount += 1 }
        func stop() { stopCount += 1 }
        func play(_ pulse: ControllerFeedbackPulse, intensity: Float) throws {
            if refuse { throw Failure.refused }
            played.append(intensity)
        }
    }

    func testOptInPreparationRateLimitAndFocusRecovery() throws {
        var clock: UInt64 = 0
        let feedback = NativeControllerFeedback(clock: { clock })
        var drivers: [Driver] = []
        feedback.register(slot: 0, generation: 1) {
            let driver = Driver($0); drivers.append(driver); return driver
        }
        let target = try XCTUnwrap(feedback.target(for: 0))
        let pulse = try XCTUnwrap(ControllerFeedbackPulse(intensity: 0.8, sharpness: 0.5))
        XCTAssertNil(feedback.target(for: 1))
        XCTAssertFalse(feedback.prepare(target))
        XCTAssertEqual(feedback.pulse(pulse, to: target), .muted)
        XCTAssertFalse(feedback.setGain(.nan))
        XCTAssertTrue(feedback.setGain(0.5))
        XCTAssertEqual(feedback.pulse(pulse, to: target), .unfocused)
        feedback.setFocused(true)
        XCTAssertEqual(feedback.pulse(pulse, to: target), .notPrepared)
        XCTAssertTrue(feedback.prepare(target))
        XCTAssertTrue(feedback.prepare(target))
        XCTAssertEqual(drivers.count, 1)
        XCTAssertEqual(feedback.pulse(pulse, to: target), .submitted)
        XCTAssertEqual(drivers[0].played, [0.4])
        XCTAssertEqual(feedback.pulse(pulse, to: target), .throttled)
        clock = NativeControllerFeedback.minimumIntervalNanoseconds
        XCTAssertEqual(feedback.pulse(pulse, to: target), .submitted)
        feedback.setFocused(false)
        XCTAssertEqual(drivers[0].stopCount, 1)
        XCTAssertEqual(feedback.pulse(pulse, to: target), .unfocused)
        feedback.setFocused(true)
        XCTAssertEqual(feedback.pulse(pulse, to: target), .notPrepared)
        XCTAssertFalse(feedback.prepare(target), "preparation churn must be throttled")
        clock = NativeControllerFeedback.minimumPreparationIntervalNanoseconds
        XCTAssertTrue(feedback.prepare(target))
        XCTAssertEqual(drivers.count, 2)
        drivers[0].invalidation()
        clock += NativeControllerFeedback.minimumIntervalNanoseconds
        XCTAssertEqual(feedback.pulse(pulse, to: target), .submitted)
        XCTAssertTrue(feedback.setGain(0))
        XCTAssertEqual(drivers[1].stopCount, 1)
        XCTAssertEqual(feedback.pulse(pulse, to: target), .muted)
    }

    func testFailureAndDisconnectInvalidateOnlyMatchingGeneration() throws {
        let feedback = NativeControllerFeedback(clock: { 100_000_000 })
        var drivers: [Driver] = []
        func register(_ generation: UInt64) {
            feedback.register(slot: 3, generation: generation) {
                let driver = Driver($0); drivers.append(driver); return driver
            }
        }
        register(1)
        let old = try XCTUnwrap(feedback.target(for: 3))
        let pulse = try XCTUnwrap(ControllerFeedbackPulse(intensity: 1, sharpness: 1))
        feedback.setFocused(true)
        feedback.setGain(1)
        XCTAssertTrue(feedback.prepare(old))
        drivers[0].refuse = true
        XCTAssertEqual(feedback.pulse(pulse, to: old), .failed)
        XCTAssertEqual(feedback.pulse(pulse, to: old), .notPrepared)
        XCTAssertEqual(drivers[0].stopCount, 1)
        register(2)
        let current = try XCTUnwrap(feedback.target(for: 3))
        XCTAssertNotEqual(old, current)
        XCTAssertEqual(feedback.pulse(pulse, to: old), .unavailable)
        XCTAssertTrue(feedback.prepare(current))
        drivers[0].invalidation()
        XCTAssertEqual(feedback.pulse(pulse, to: current), .submitted)
        feedback.invalidatePrepared()
        XCTAssertEqual(feedback.pulse(pulse, to: current), .notPrepared)
        feedback.stop()
        XCTAssertNil(feedback.target(for: 3))
        XCTAssertEqual(feedback.pulse(pulse, to: current), .unavailable)
    }

    func testInputOverflowAndStopDropPreparedFeedback() throws {
        let input = NativeSceneInput()
        var driver: Driver?
        input.feedback.register(slot: 0, generation: 1) {
            let value = Driver($0); driver = value; return value
        }
        input.feedback.setGain(1)
        input.enqueue(.focus(true))
        let target = try XCTUnwrap(input.feedback.target(for: 0))
        XCTAssertTrue(input.feedback.prepare(target))
        for _ in 0...NativeSceneInput.maximumPendingEvents { input.enqueue(.key(1, down: true)) }
        XCTAssertEqual(input.overflowCount, 1)
        XCTAssertEqual(driver?.stopCount, 1)
        input.stop()
        XCTAssertNil(input.feedback.target(for: 0))
        XCTAssertNil(ControllerFeedbackPulse(intensity: -0.01, sharpness: 0.5))
        XCTAssertNil(ControllerFeedbackPulse(intensity: 0.5, sharpness: .infinity))
    }
}
