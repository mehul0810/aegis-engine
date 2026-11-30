@testable import AegisPlatform
import Metal
import XCTest

final class NativeFrameSubmissionsTests: XCTestCase {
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

    func testMetalCompletionClearsPendingWorkAfterClose() throws {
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
        gate.signaledValue = 1
        wait(for: [completed], timeout: 5)
        XCTAssertEqual(submissions.pending, 0)
        XCTAssertEqual(buffer.contents().load(as: UInt8.self), 0xA5)
    }
}
