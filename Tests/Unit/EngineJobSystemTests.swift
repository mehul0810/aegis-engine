import XCTest
@testable import AegisCore

final class EngineJobSystemTests: XCTestCase, @unchecked Sendable {
    private enum FixtureError: Error, Equatable {
        case expected
    }

    func testConfigurationBoundsWorkerAndQueueBudgets() {
        XCTAssertNil(EngineJobSystemConfiguration(maximumConcurrentJobs: 2,
                                                   maximumQueuedJobs: 1,
                                                   activeProcessorCount: 1))
        XCTAssertNil(EngineJobSystemConfiguration(maximumConcurrentJobs: 1,
                                                   maximumQueuedJobs: 0,
                                                   activeProcessorCount: 1))
        XCTAssertNil(EngineJobSystemConfiguration(maximumConcurrentJobs: 1,
                                                   maximumQueuedJobs: EngineJobSystemConfiguration.maximumPendingQueueLimit + 1,
                                                   activeProcessorCount: 1))
        XCTAssertNotNil(EngineJobSystemConfiguration(maximumConcurrentJobs: 1,
                                                      maximumQueuedJobs: 1,
                                                      activeProcessorCount: 1))
    }

    func testPendingQueueIsBoundedAndQueueWaitMetricsAreRecorded() async throws {
        let system = EngineJobSystem(configuration: try XCTUnwrap(
            EngineJobSystemConfiguration(maximumConcurrentJobs: 1, maximumQueuedJobs: 1,
                                         activeProcessorCount: 1)))
        let gate = JobGate()
        let firstStarted = expectation(description: "first job started")
        let first = try system.submit {
            firstStarted.fulfill()
            await gate.pause()
            return 1
        }
        await fulfillment(of: [firstStarted], timeout: 3)

        let second = try system.submit { 2 }
        XCTAssertThrowsError(try system.submit { 3 }) { error in
            XCTAssertEqual(error as? EngineJobSystemError, .queueFull(limit: 1))
        }
        let pendingMetrics = system.metrics
        XCTAssertEqual(pendingMetrics.runningJobCount, 1)
        XCTAssertEqual(pendingMetrics.queuedJobCount, 1)
        XCTAssertEqual(pendingMetrics.submittedCount, 2)
        XCTAssertEqual(pendingMetrics.rejectedCount, 1)
        XCTAssertEqual(pendingMetrics.peakQueueDepth, 1)

        await gate.release()
        let firstValue = try await first.value()
        let secondValue = try await second.value()
        await system.shutdown()

        XCTAssertEqual(firstValue, 1)
        XCTAssertEqual(secondValue, 2)
        let completedMetrics = system.metrics
        XCTAssertEqual(completedMetrics.succeededCount, 2)
        XCTAssertEqual(completedMetrics.failedCount, 0)
        XCTAssertEqual(completedMetrics.queuedJobCount, 0)
        XCTAssertEqual(completedMetrics.runningJobCount, 0)
        XCTAssertGreaterThanOrEqual(completedMetrics.cumulativeQueueWaitNanoseconds,
                                    completedMetrics.maximumQueueWaitNanoseconds)
    }

    func testDependenciesWaitForSuccessAndPropagateFailure() async throws {
        let system = EngineJobSystem(configuration: try XCTUnwrap(
            EngineJobSystemConfiguration(maximumConcurrentJobs: 2, maximumQueuedJobs: 4,
                                         activeProcessorCount: 2)))
        let prerequisite = try system.submit { 4 }
        let successfulDependent = try system.submit(dependencies: [prerequisite.dependency]) { 8 }
        let prerequisiteValue = try await prerequisite.value()
        let dependentValue = try await successfulDependent.value()
        XCTAssertEqual(prerequisiteValue, 4)
        XCTAssertEqual(dependentValue, 8)

        let failed = try system.submit { () throws -> Int in throw FixtureError.expected }
        let dependentRan = LockedFlag()
        let dependent = try system.submit(dependencies: [failed.dependency]) {
            dependentRan.set()
            return 9
        }

        do {
            _ = try await failed.value()
            XCTFail("failed job returned a value")
        } catch let error as FixtureError {
            XCTAssertEqual(error, .expected)
        }
        do {
            _ = try await dependent.value()
            XCTFail("dependent job ran after a failed prerequisite")
        } catch let error as EngineJobSystemError {
            XCTAssertEqual(error, .dependencyFailed(jobIdentifier: failed.identifier))
        }
        XCTAssertFalse(dependentRan.value)

        let otherSystem = EngineJobSystem(configuration: try XCTUnwrap(
            EngineJobSystemConfiguration(maximumConcurrentJobs: 1, maximumQueuedJobs: 1,
                                         activeProcessorCount: 1)))
        let otherJob = try otherSystem.submit { 1 }
        XCTAssertThrowsError(try system.submit(dependencies: [otherJob.dependency]) { 2 }) {
            XCTAssertEqual($0 as? EngineJobSystemError, .foreignDependency)
        }
        await system.shutdown()
        await otherSystem.shutdown()
    }

    func testHandleCancellationRemovesQueuedWorkAndCancelsRunningWorkCooperatively() async throws {
        let system = EngineJobSystem(configuration: try XCTUnwrap(
            EngineJobSystemConfiguration(maximumConcurrentJobs: 1, maximumQueuedJobs: 2,
                                         activeProcessorCount: 1)))
        let gate = JobGate()
        let firstStarted = expectation(description: "running job started")
        let running = try system.submit {
            firstStarted.fulfill()
            await gate.pause()
            try Task.checkCancellation()
            return 1
        }
        await fulfillment(of: [firstStarted], timeout: 3)
        let queued = try system.submit { 2 }

        running.cancel()
        queued.cancel()
        do {
            _ = try await queued.value()
            XCTFail("explicitly canceled queued work returned a value")
        } catch is CancellationError {
            // Queued cancellation resolves the handle immediately.
        }
        await gate.release()
        do {
            _ = try await running.value()
            XCTFail("cooperative running work ignored handle cancellation")
        } catch is CancellationError {
            // Running work observes cancellation after its gate is released.
        }

        let metrics = system.metrics
        XCTAssertEqual(metrics.queuedJobCount, 0)
        XCTAssertEqual(metrics.runningJobCount, 0)
        XCTAssertEqual(metrics.cancelledCount, 2)
        await system.shutdown()
    }

    func testShutdownCancelsQueuedAndCooperativeRunningJobs() async throws {
        let system = EngineJobSystem(configuration: try XCTUnwrap(
            EngineJobSystemConfiguration(maximumConcurrentJobs: 1, maximumQueuedJobs: 2,
                                         activeProcessorCount: 1)))
        let gate = JobGate()
        let firstStarted = expectation(description: "running job started")
        let running = try system.submit {
            firstStarted.fulfill()
            await gate.pause()
            try Task.checkCancellation()
            return 1
        }
        await fulfillment(of: [firstStarted], timeout: 3)
        let queued = try system.submit { 2 }

        let shutdown = Task { await system.shutdown() }
        do {
            _ = try await queued.value()
            XCTFail("queued work survived shutdown")
        } catch is CancellationError {
            // Expected: queued work is removed and its handle is resolved immediately.
        }
        await gate.release()
        do {
            _ = try await running.value()
            XCTFail("cooperative running work ignored cancellation")
        } catch is CancellationError {
            // Expected after the operation observes the task cancellation.
        }
        await shutdown.value

        let metrics = system.metrics
        XCTAssertEqual(metrics.queuedJobCount, 0)
        XCTAssertEqual(metrics.runningJobCount, 0)
        XCTAssertEqual(metrics.cancelledCount, 2)
        XCTAssertThrowsError(try system.submit { 3 }) {
            XCTAssertEqual($0 as? EngineJobSystemError, .alreadyShutDown)
        }
    }

    private actor JobGate {
        private var continuation: CheckedContinuation<Void, Never>?
        private var isReleased = false

        func pause() async {
            guard !isReleased else { return }
            await withCheckedContinuation { continuation in
                self.continuation = continuation
            }
        }

        func release() {
            isReleased = true
            continuation?.resume()
            continuation = nil
        }
    }

    private final class LockedFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var storage = false

        var value: Bool {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }

        func set() {
            lock.lock()
            defer { lock.unlock() }
            storage = true
        }
    }
}
