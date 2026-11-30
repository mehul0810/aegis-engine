import AegisMetal
import Metal
import XCTest

final class StreetOffscreenFramePoolTests: XCTestCase {
    func testPoolRejectsOverBudgetAndWrongQueueAndKeepsRetiringSlotBusy() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let otherQueue = try XCTUnwrap(device.makeCommandQueue())
        let plan = try XCTUnwrap(OffscreenFramePlan(width: 64, height: 64, maximumBufferBytes: device.maxBufferLength,
                                                    budgetBytes: 1024 * 1024))
        typealias Pool = StreetOffscreenFramePool
        for capacity in [0, 4] {
            XCTAssertThrowsError(try Pool(queue: queue, plan: plan, capacity: capacity, budgetBytes: .max)) {
                XCTAssertEqual($0 as? Pool.PoolError, .invalidCapacity)
            }
        }
        XCTAssertThrowsError(try Pool(queue: queue, plan: plan, capacity: 2, budgetBytes: plan.estimatedTotalBytes * 2 - 1)) {
            XCTAssertEqual($0 as? Pool.PoolError, .budgetExceeded)
        }
        let pool = try Pool(queue: queue, plan: plan, capacity: 1, budgetBytes: plan.estimatedTotalBytes)
        let ticket = try XCTUnwrap(pool.acquire())
        let otherCommand = try XCTUnwrap(otherQueue.makeCommandBuffer())
        XCTAssertThrowsError(try pool.submit(ticket, command: otherCommand)) {
            XCTAssertEqual($0 as? Pool.PoolError, .invalidSubmission)
        }

        let command = try XCTUnwrap(queue.makeCommandBuffer())
        let gate = try XCTUnwrap(device.makeSharedEvent())
        defer { gate.signaledValue = 1 }
        command.encodeWaitForEvent(gate, value: 1)
        try pool.submit(ticket, command: command)
        XCTAssertNil(pool.bindings(for: ticket))
        XCTAssertNil(pool.readback(for: ticket))
        pool.release(ticket)
        XCTAssertNil(pool.acquire())

        gate.signaledValue = 1
        command.waitUntilCompleted()
        XCTAssertEqual(command.status, .completed)
        let replacement = try XCTUnwrap(pool.acquire())
        XCTAssertNotEqual(ticket, replacement)
        XCTAssertNil(pool.bindings(for: ticket))
        pool.release(ticket)
        XCTAssertNil(pool.acquire())
        pool.release(replacement)
        XCTAssertNotNil(pool.acquire())
    }
}
