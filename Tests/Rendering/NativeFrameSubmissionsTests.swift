@testable import AegisPlatform
import Metal
import XCTest

final class NativeFrameSubmissionsTests: XCTestCase {
    func testGPUFailureClosesAdmissionAndKeepsOtherCommittedFrameUntilRetirement() async throws {
        let submissions = NativeFrameSubmissions()
        let failed = try XCTUnwrap(submissions.reserve())
        let stillRunning = try XCTUnwrap(submissions.reserve())
        let reserved = try XCTUnwrap(submissions.reserve())
        XCTAssertTrue(submissions.submit(failed))
        XCTAssertTrue(submissions.submit(stillRunning))

        XCTAssertTrue(submissions.failGPUCompletion(failed))
        XCTAssertTrue(submissions.hasGPUFailure)
        XCTAssertTrue(submissions.metrics.isClosed)
        XCTAssertNil(submissions.reserve())
        XCTAssertFalse(submissions.submit(reserved))
        XCTAssertEqual(submissions.metrics.pendingCount, 1)
        let premature = await submissions.waitForRetirement(timeout: 0.01)
        XCTAssertFalse(premature)
        XCTAssertFalse(submissions.failGPUCompletion(failed))
        submissions.complete(stillRunning)
        let retired = await submissions.waitForRetirement(timeout: 1)
        XCTAssertTrue(retired)
        XCTAssertEqual(submissions.metrics.retiredCount, 2)

        let restarted = NativeFrameSubmissions()
        XCTAssertFalse(restarted.failGPUCompletion(stillRunning))
        XCTAssertFalse(restarted.hasGPUFailure)
        XCTAssertNotNil(restarted.reserve())
    }

    func testStaleOrUnsubmittedGPUFailureCannotCloseAdmission() throws {
        let submissions = NativeFrameSubmissions()
        let unsubmitted = try XCTUnwrap(submissions.reserve())
        XCTAssertFalse(submissions.failGPUCompletion(unsubmitted))
        submissions.abandon(unsubmitted)
        let replacement = try XCTUnwrap(submissions.reserve())
        XCTAssertTrue(submissions.submit(replacement))
        XCTAssertFalse(submissions.failGPUCompletion(unsubmitted))
        XCTAssertFalse(submissions.metrics.isClosed)
        submissions.complete(replacement)
    }
    func testCapacityAndStaleCallbacks() throws {
        let submissions = NativeFrameSubmissions()
        let first = try XCTUnwrap(submissions.reserve())
        let second = try XCTUnwrap(submissions.reserve())
        let third = try XCTUnwrap(submissions.reserve())
        XCTAssertNil(submissions.reserve())

        XCTAssertTrue(submissions.submit(first))
        XCTAssertFalse(submissions.submit(first))
        submissions.abandon(first)
        XCTAssertEqual(submissions.pending, 1)
        XCTAssertNil(submissions.reserve())

        submissions.complete(first)
        let replacement = try XCTUnwrap(submissions.reserve())
        XCTAssertTrue(submissions.submit(replacement))
        submissions.complete(first)
        submissions.abandon(first)
        XCTAssertEqual(submissions.pending, 1)
        XCTAssertNil(submissions.reserve())
        submissions.abandon(second)
        submissions.abandon(third)
        submissions.complete(replacement)
        XCTAssertEqual(submissions.pending, 0)
    }

    func testTicketsCannotMutateAnotherDriversSlots() throws {
        let old = NativeFrameSubmissions()
        let restarted = NativeFrameSubmissions()
        let stale = try XCTUnwrap(old.reserve())
        let current = try XCTUnwrap(restarted.reserve())
        XCTAssertEqual(stale.slot, current.slot)
        XCTAssertNotEqual(stale, current)
        XCTAssertTrue(old.submit(stale))
        old.close()

        XCTAssertFalse(restarted.submit(stale))
        restarted.abandon(stale)
        XCTAssertTrue(restarted.submit(current))
        restarted.complete(stale)
        XCTAssertEqual(restarted.pending, 1)
        old.complete(stale)
        XCTAssertEqual(old.pending, 0)
        restarted.complete(current)
        XCTAssertEqual(restarted.pending, 0)
    }

    func testShutdownCancelsReservationsAndPreservesSubmittedWork() throws {
        let submissions = NativeFrameSubmissions()
        let reserved = try XCTUnwrap(submissions.reserve())
        let submitted = try XCTUnwrap(submissions.reserve())
        XCTAssertTrue(submissions.submit(submitted))
        submissions.close()
        submissions.close()
        XCTAssertNil(submissions.reserve())
        XCTAssertFalse(submissions.submit(reserved))
        XCTAssertEqual(submissions.pending, 1)
        submissions.complete(submitted)
        XCTAssertEqual(submissions.pending, 0)
        XCTAssertNil(submissions.reserve())

        // A new driver has an independent budget even while an old callback is outstanding.
        let restarted = NativeFrameSubmissions()
        XCTAssertNotNil(restarted.reserve())
    }

    func testTargetGenerationReplacementWaitsForReservationsAndCommittedFrames() throws {
        let submissions = NativeFrameSubmissions()
        XCTAssertTrue(submissions.canReplaceTargetGeneration)

        let reservation = try XCTUnwrap(submissions.reserve())
        XCTAssertFalse(submissions.canReplaceTargetGeneration)
        submissions.abandon(reservation)
        XCTAssertTrue(submissions.canReplaceTargetGeneration)

        let ticket = try XCTUnwrap(submissions.reserve())
        XCTAssertTrue(submissions.submit(ticket))
        XCTAssertFalse(submissions.canReplaceTargetGeneration)
        submissions.close()
        XCTAssertFalse(submissions.canReplaceTargetGeneration)
        submissions.complete(ticket)
        XCTAssertTrue(submissions.canReplaceTargetGeneration)
    }

    func testTimedRetirementKeepsCommittedFrameUntilCompletionAndTracksCounters() async throws {
        let oldSession = NativeFrameSubmissions()
        let ticket = try XCTUnwrap(oldSession.reserve())
        XCTAssertTrue(oldSession.submit(ticket))
        oldSession.close()

        for _ in 0..<4 {
            let timedOut = await oldSession.waitForRetirement(timeout: 0.01)
            XCTAssertFalse(timedOut)
            XCTAssertEqual(oldSession.pendingRetirementWaiterCount, 0)
        }
        XCTAssertEqual(oldSession.retirementObserverRegistrationCount, 1)
        XCTAssertEqual(oldSession.metrics.pendingCount, 1)
        XCTAssertTrue(oldSession.metrics.isClosed)
        XCTAssertEqual(oldSession.metrics.submittedCount, 1)
        XCTAssertEqual(oldSession.metrics.retiredCount, 0)
        XCTAssertEqual(oldSession.metrics.peakPendingCount, 1)

        let newSession = NativeFrameSubmissions()
        let newTicket = try XCTUnwrap(newSession.reserve())
        XCTAssertTrue(newSession.submit(newTicket))
        oldSession.complete(ticket)
        XCTAssertEqual(oldSession.metrics.pendingCount, 0)
        XCTAssertEqual(newSession.metrics.pendingCount, 1)
        XCTAssertEqual(newSession.metrics.retiredCount, 0)

        newSession.close()
        newSession.complete(newTicket)
        let retired = await newSession.waitForRetirement(timeout: 1)
        XCTAssertTrue(retired)
        XCTAssertEqual(newSession.metrics.pendingCount, 0)
        XCTAssertEqual(newSession.metrics.retiredCount, 1)
    }

    func testPendingFailureIsCountedUntilFirstFaultPublicationReturns() async throws {
        let entered = expectation(description: "first failure is reporting")
        entered.assertForOverFulfill = true
        let resume = DispatchSemaphore(value: 0)
        defer { resume.signal() }
        let frames = NativeFrameSubmissions {
            entered.fulfill()
            _ = resume.wait(timeout: .now() + 3)
        }
        let first = try XCTUnwrap(frames.reserve())
        let second = try XCTUnwrap(frames.reserve())
        XCTAssertTrue(frames.submit(first))
        XCTAssertTrue(frames.submit(second))
        let callback = Task.detached { frames.failGPUCompletion(first) }
        await fulfillment(of: [entered], timeout: 1)
        XCTAssertTrue(frames.failGPUCompletion(second))
        frames.complete(first)
        XCTAssertFalse(frames.failGPUCompletion(first))
        XCTAssertEqual(frames.pending, 1)
        XCTAssertFalse(frames.canReplaceTargetGeneration)
        XCTAssertNil(frames.reserve())
        let early = await frames.waitForRetirement(timeout: 0.01)
        XCTAssertFalse(early)
        resume.signal()
        let accepted = await callback.value
        XCTAssertTrue(accepted)
        let late = await frames.waitForRetirement(timeout: 1)
        XCTAssertTrue(late)
        XCTAssertEqual(frames.metrics.retiredCount, 2)
        XCTAssertEqual(frames.pending, 0)
    }

    func testMetalCompletionClearsPendingWorkAfterClose() async throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let command = try XCTUnwrap(queue.makeCommandBuffer())
        let gate = try XCTUnwrap(device.makeSharedEvent())
        command.encodeWaitForEvent(gate, value: 1)
        let buffer = try XCTUnwrap(device.makeBuffer(length: 256, options: .storageModeShared))
        let blit = try XCTUnwrap(command.makeBlitCommandEncoder())
        blit.fill(buffer: buffer, range: 0..<256, value: 0xA5)
        blit.endEncoding()
        let submissions = NativeFrameSubmissions()
        let ticket = try XCTUnwrap(submissions.reserve())
        let completed = expectation(description: "Metal completion releases the slot")
        XCTAssertTrue(submissions.submit(ticket))
        command.addCompletedHandler { command in
            submissions.complete(ticket)
            XCTAssertEqual(command.status, .completed)
            completed.fulfill()
        }
        command.commit()
        submissions.close()
        XCTAssertNil(submissions.reserve())
        XCTAssertEqual(submissions.pending, 1)
        let premature = await submissions.waitForRetirement(timeout: 0.01)
        XCTAssertFalse(premature)
        XCTAssertEqual(submissions.pendingRetirementWaiterCount, 0)
        XCTAssertEqual(submissions.pending, 1)
        gate.signaledValue = 1
        let retired = await submissions.waitForRetirement(timeout: 5)
        XCTAssertTrue(retired)
        await fulfillment(of: [completed], timeout: 5)
        XCTAssertEqual(submissions.pending, 0)
        XCTAssertEqual(buffer.contents().load(as: UInt8.self), 0xA5)
    }
}
