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
        XCTAssertNil(EngineJobSystemConfiguration(maximumConcurrentJobs: 1,
                                                   maximumQueuedJobs: 1,
                                                   maximumOutstandingMemoryBytes: 0,
                                                   activeProcessorCount: 1))
    }

    func testDeclaredMemoryBudgetCoversQueuedAndRunningOperations() async throws {
        let system = EngineJobSystem(configuration: try XCTUnwrap(
            EngineJobSystemConfiguration(maximumConcurrentJobs: 1, maximumQueuedJobs: 2,
                                         maximumOutstandingMemoryBytes: 10, activeProcessorCount: 1)))
        let gate = JobGate()
        let started = expectation(description: "first job started")
        let first = try system.submit(estimatedMemoryBytes: 7) {
            started.fulfill()
            await gate.pause()
            return 1
        }
        await fulfillment(of: [started], timeout: 3)
        let queued = try system.submit(estimatedMemoryBytes: 3) { 2 }
        XCTAssertThrowsError(try system.submit(estimatedMemoryBytes: 1) { 3 }) {
            XCTAssertEqual($0 as? EngineJobSystemError, .memoryBudgetFull(limit: 10))
        }
        XCTAssertEqual(system.metrics.reservedMemoryBytes, 10)
        XCTAssertEqual(system.metrics.peakReservedMemoryBytes, 10)

        await gate.release()
        let firstValue = try await first.value()
        let queuedValue = try await queued.value()
        XCTAssertEqual(firstValue, 1)
        XCTAssertEqual(queuedValue, 2)
        XCTAssertEqual(system.metrics.measuredExecutionCount, 0)
        XCTAssertEqual(system.metrics.cumulativeExecutionNanoseconds, 0)
        XCTAssertEqual(system.metrics.maximumExecutionNanoseconds, 0)
        XCTAssertEqual(system.metrics.reservedMemoryBytes, 0)
    }

    func testInvalidMemoryEstimatesAreRejected() throws {
        let system = EngineJobSystem(configuration: try XCTUnwrap(
            EngineJobSystemConfiguration(maximumConcurrentJobs: 1, maximumQueuedJobs: 1,
                                         maximumOutstandingMemoryBytes: 8, activeProcessorCount: 1)))
        for estimate in [0, -1, 9] {
            XCTAssertThrowsError(try system.submit(estimatedMemoryBytes: estimate) { 1 }) {
                XCTAssertEqual($0 as? EngineJobSystemError, .invalidMemoryEstimate)
            }
        }
    }

    func testExistingDrainAndAdmissionErrorCasesRemainSourceCompatible() {
        XCTAssertEqual(EngineJobDrainResult.cancelled, .cancelled)
        XCTAssertEqual(EngineJobDrainResult.tooManyWaiters(limit: 64), .tooManyWaiters(limit: 64))
        XCTAssertEqual(EngineRuntimeDrainResult.cancelled, .cancelled)
        XCTAssertEqual(EngineRuntimeDrainResult.tooManyWaiters(limit: 64), .tooManyWaiters(limit: 64))
        XCTAssertEqual(EngineJobSystemError.invalidMemoryEstimate, .invalidMemoryEstimate)
        XCTAssertEqual(EngineJobSystemError.memoryBudgetFull(limit: 10), .memoryBudgetFull(limit: 10))
    }

    func testLegacySubmitAndRuntimeSubmitJobOverloadsRemainSourceCompatible() async throws {
        let schedulerConfiguration = try XCTUnwrap(EngineJobSystemConfiguration(
            maximumConcurrentJobs: 1, maximumQueuedJobs: 1,
            maximumOutstandingMemoryBytes: 8, activeProcessorCount: 1
        ))
        let scheduler = EngineJobSystem(configuration: schedulerConfiguration)
        let schedulerGate = JobGate()
        let schedulerStarted = expectation(description: "legacy scheduler job started")
        let schedulerHandle = try scheduler.submit {
            schedulerStarted.fulfill()
            await schedulerGate.pause()
            return 41
        }
        await fulfillment(of: [schedulerStarted], timeout: 3)
        XCTAssertEqual(scheduler.metrics.reservedMemoryBytes, 8)
        await schedulerGate.release()
        let schedulerValue = try await schedulerHandle.value()
        XCTAssertEqual(schedulerValue, 41)
        let schedulerShutdown = await scheduler.shutdown()
        XCTAssertTrue(schedulerShutdown)

        let runtime = EngineRuntime(configuration: .nativeLab,
                                     jobSystemConfiguration: schedulerConfiguration)
        try runtime.start()
        let runtimeGate = JobGate()
        let runtimeStarted = expectation(description: "legacy runtime job started")
        let runtimeHandle = try runtime.submitJob {
            runtimeStarted.fulfill()
            await runtimeGate.pause()
            return 42
        }
        await fulfillment(of: [runtimeStarted], timeout: 3)
        XCTAssertEqual(runtime.jobMetrics?.reservedMemoryBytes, 8)
        await runtimeGate.release()
        let runtimeValue = try await runtimeHandle.value()
        XCTAssertEqual(runtimeValue, 42)
        let drained = await runtime.shutdownAndDrain(timeout: 2)
        XCTAssertEqual(drained, .drained)
        XCTAssertTrue(runtime.shutdown().completed)
    }

    func testPendingQueueIsBoundedAndQueueWaitMetricsAreRecorded() async throws {
        let system = EngineJobSystem(configuration: try XCTUnwrap(
            EngineJobSystemConfiguration(maximumConcurrentJobs: 1, maximumQueuedJobs: 1,
                                         activeProcessorCount: 1)))
        let gate = JobGate()
        let firstStarted = expectation(description: "first job started")
        let first = try system.submit(estimatedMemoryBytes: 1) {
            firstStarted.fulfill()
            await gate.pause()
            return 1
        }
        await fulfillment(of: [firstStarted], timeout: 3)

        let second = try system.submit(estimatedMemoryBytes: 1) { 2 }
        XCTAssertThrowsError(try system.submit(estimatedMemoryBytes: 1) { 3 }) { error in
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

    func testExecutionMetricsCountOnlyDispatchedJobsAcrossAllOutcomes() async throws {
        var configuration = try XCTUnwrap(
            EngineJobSystemConfiguration(maximumConcurrentJobs: 1, maximumQueuedJobs: 4,
                                         activeProcessorCount: 1))
        configuration.measuresExecutionTime = true
        let system = EngineJobSystem(configuration: configuration)
        let gate = JobGate()
        let started = expectation(description: "running work entered its operation")
        let running = try system.submit(estimatedMemoryBytes: 1) {
            started.fulfill()
            await gate.pause()
            return 1
        }
        await fulfillment(of: [started], timeout: 3)
        let removed = try system.submit(estimatedMemoryBytes: 1) { 2 }
        let failure = try system.submit(estimatedMemoryBytes: 1) { () throws -> Int in
            throw FixtureError.expected
        }
        let dependent = try system.submit(dependencies: [failure.dependency], estimatedMemoryBytes: 1) { 3 }
        removed.cancel()
        XCTAssertEqual(system.metrics.measuredExecutionCount, 0)
        await gate.release()
        let value = try await running.value()
        XCTAssertEqual(value, 1)
        do { _ = try await failure.value(); XCTFail("failure unexpectedly succeeded") }
        catch { XCTAssertEqual(error as? FixtureError, .expected) }
        do { _ = try await dependent.value(); XCTFail("dependent unexpectedly ran") }
        catch { XCTAssertEqual(error as? EngineJobSystemError, .dependencyFailed(jobIdentifier: failure.identifier)) }
        do { _ = try await removed.value(); XCTFail("removed job unexpectedly ran") }
        catch is CancellationError {}

        let cancellationGate = JobGate()
        let cancellationStarted = expectation(description: "cancelled work entered its operation")
        let cancelled = try system.submit(estimatedMemoryBytes: 1) {
            cancellationStarted.fulfill()
            await cancellationGate.pause()
        }
        await fulfillment(of: [cancellationStarted], timeout: 3)
        cancelled.cancel()
        XCTAssertEqual(system.metrics.measuredExecutionCount, 2)
        await cancellationGate.release()
        do { try await cancelled.value(); XCTFail("running cancellation was not observed") }
        catch is CancellationError {}
        await system.shutdown()
        let metrics = system.metrics
        XCTAssertEqual(metrics.measuredExecutionCount, 3)
        XCTAssertEqual(metrics.succeededCount, 1)
        XCTAssertEqual(metrics.failedCount, 2)
        XCTAssertEqual(metrics.cancelledCount, 2)
        XCTAssertGreaterThanOrEqual(metrics.cumulativeExecutionNanoseconds, metrics.maximumExecutionNanoseconds)
    }

    func testExecutionMetricIsPublishedAfterCompletionCallbackFinishes() async throws {
        var configuration = try XCTUnwrap(
            EngineJobSystemConfiguration(maximumConcurrentJobs: 1, maximumQueuedJobs: 1,
                                         activeProcessorCount: 1))
        configuration.measuresExecutionTime = true
        let system = EngineJobSystem(configuration: configuration)
        let callbackGate = JobGate()
        let callbackStarted = expectation(description: "completion callback entered")
        let handle = try system.submit(estimatedMemoryBytes: 1, operation: { 42 }, onCompletion: { _ in
            callbackStarted.fulfill()
            await callbackGate.pause()
        })
        await fulfillment(of: [callbackStarted], timeout: 3)
        XCTAssertEqual(system.metrics.measuredExecutionCount, 0)
        await callbackGate.release()
        let value = try await handle.value()
        XCTAssertEqual(value, 42)
        XCTAssertEqual(system.metrics.measuredExecutionCount, 1)
        await system.shutdown()
    }

    func testDependenciesWaitForSuccessAndPropagateFailure() async throws {
        let system = EngineJobSystem(configuration: try XCTUnwrap(
            EngineJobSystemConfiguration(maximumConcurrentJobs: 2, maximumQueuedJobs: 4,
                                         activeProcessorCount: 2)))
        let prerequisite = try system.submit(estimatedMemoryBytes: 1) { 4 }
        let successfulDependent = try system.submit(dependencies: [prerequisite.dependency], estimatedMemoryBytes: 1) { 8 }
        let prerequisiteValue = try await prerequisite.value()
        let dependentValue = try await successfulDependent.value()
        XCTAssertEqual(prerequisiteValue, 4)
        XCTAssertEqual(dependentValue, 8)

        let failed = try system.submit(estimatedMemoryBytes: 1) { () throws -> Int in throw FixtureError.expected }
        let dependentRan = LockedFlag()
        let dependent = try system.submit(dependencies: [failed.dependency], estimatedMemoryBytes: 1) {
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
        let otherJob = try otherSystem.submit(estimatedMemoryBytes: 1) { 1 }
        XCTAssertThrowsError(try system.submit(dependencies: [otherJob.dependency], estimatedMemoryBytes: 1) { 2 }) {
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
        let running = try system.submit(estimatedMemoryBytes: 1) {
            firstStarted.fulfill()
            await gate.pause()
            try Task.checkCancellation()
            return 1
        }
        await fulfillment(of: [firstStarted], timeout: 3)
        let queued = try system.submit(estimatedMemoryBytes: 1) { 2 }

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

        await system.shutdown()
        let metrics = system.metrics
        XCTAssertEqual(metrics.queuedJobCount, 0)
        XCTAssertEqual(metrics.runningJobCount, 0)
        XCTAssertEqual(metrics.cancelledCount, 2)
    }

    func testHandleCancellationCanReadExecutorMetrics() async throws {
        let system = EngineJobSystem(configuration: try XCTUnwrap(
            EngineJobSystemConfiguration(maximumConcurrentJobs: 1, maximumQueuedJobs: 1,
                                         activeProcessorCount: 1)))
        let gate = JobGate()
        let started = expectation(description: "job installed its cancellation handler")
        let returned = expectation(description: "handle cancellation returned")
        let observedMetrics = LockedFlag()
        let handle = try system.submit(estimatedMemoryBytes: 1) {
            await withTaskCancellationHandler {
                started.fulfill()
                await gate.pause()
            } onCancel: {
                if system.metrics.runningJobCount == 1 { observedMetrics.set() }
            }
        }
        await fulfillment(of: [started], timeout: 3)
        Task.detached {
            handle.cancel()
            returned.fulfill()
        }
        await fulfillment(of: [returned], timeout: 3)
        XCTAssertTrue(observedMetrics.value)
        await gate.release()
        guard observedMetrics.value else { return }
        let result = await system.drain(timeout: 2)
        XCTAssertEqual(result, .drained)
        XCTAssertEqual(system.metrics.cancelledCount, 1)
    }

    func testCancellingAHandleValueWaiterRemovesItsContinuation() async throws {
        let system = EngineJobSystem(configuration: try XCTUnwrap(
            EngineJobSystemConfiguration(maximumConcurrentJobs: 1, maximumQueuedJobs: 1,
                                         activeProcessorCount: 1)))
        let gate = JobGate()
        let started = expectation(description: "job started")
        let handle = try system.submit(estimatedMemoryBytes: 1) {
            started.fulfill()
            await gate.pause()
            return 5
        }
        await fulfillment(of: [started], timeout: 3)
        let waiter = Task {
            do {
                _ = try await handle.value()
                return false
            } catch is CancellationError {
                return true
            } catch {
                return false
            }
        }
        await Task.yield()
        waiter.cancel()
        let waiterCancelled = await waiter.value
        XCTAssertTrue(waiterCancelled)
        await gate.release()
        let value = try await handle.value()
        XCTAssertEqual(value, 5)
        await system.shutdown()
    }

    func testDrainWaitersAreCancellableAndBounded() async throws {
        let system = EngineJobSystem(configuration: try XCTUnwrap(
            EngineJobSystemConfiguration(maximumConcurrentJobs: 1, maximumQueuedJobs: 1,
                                         activeProcessorCount: 1)))
        let gate = JobGate()
        let started = expectation(description: "job started")
        let job = try system.submit(estimatedMemoryBytes: 1) {
            started.fulfill()
            await gate.pause()
            try Task.checkCancellation()
            return 1
        }
        await fulfillment(of: [started], timeout: 3)

        let limit = EngineJobSystem.maximumDrainWaiters
        let overflow = EngineJobDrainResult.tooManyWaiters(limit: limit)
        let saturated = expectation(description: "one drain call was rejected by the waiter limit")
        // Any call can be the overflow. Its result confirms that the other calls reached admission.
        let waiters = (0...limit).map { _ in
            Task {
                let result = await system.drain(timeout: 30)
                if result == overflow { saturated.fulfill() }
                return result
            }
        }
        await fulfillment(of: [saturated], timeout: 3)
        XCTAssertEqual(system.pendingDrainWaiterCount, limit)
        let shutdownWaiter = Task { await system.shutdown() }

        for waiter in waiters { waiter.cancel() }
        var results: [EngineJobDrainResult] = []
        for waiter in waiters { results.append(await waiter.value) }
        XCTAssertEqual(results.filter { $0 == overflow }.count, 1)
        XCTAssertEqual(results.filter { $0 == .cancelled }.count, limit)
        XCTAssertEqual(system.pendingDrainWaiterCount, 0)
        await gate.release()
        do { _ = try await job.value() } catch is CancellationError {}
        let shutdownWaitCompleted = await shutdownWaiter.value
        XCTAssertTrue(shutdownWaitCompleted)
    }

    func testSequentialDrainCancellationRemovesLongTimeoutRegistrations() async throws {
        let system = EngineJobSystem(configuration: try XCTUnwrap(
            EngineJobSystemConfiguration(maximumConcurrentJobs: 1, maximumQueuedJobs: 1,
                                         activeProcessorCount: 1)))
        let gate = JobGate()
        let started = expectation(description: "non-cooperative job started")
        let job = try system.submit(estimatedMemoryBytes: 1) {
            started.fulfill()
            await gate.pause()
            try Task.checkCancellation()
            return 1
        }
        await fulfillment(of: [started], timeout: 3)

        let clock = ContinuousClock()
        for _ in 0..<128 {
            let waiter = Task { await system.drain(timeout: 60) }
            let admissionDeadline = clock.now.advanced(by: .seconds(3))
            // Yielding does not guarantee another task runs. Observe its registration before canceling it.
            while system.pendingDrainWaiterCount == 0 && clock.now < admissionDeadline {
                await Task.yield()
            }
            let registered = system.pendingDrainWaiterCount
            XCTAssertEqual(registered, 1)
            waiter.cancel()
            let result = await waiter.value
            XCTAssertEqual(result, .cancelled)
            XCTAssertEqual(system.pendingDrainWaiterCount, 0)
            if registered != 1 { break }
        }

        await gate.release()
        do { _ = try await job.value() } catch is CancellationError {}
        await system.shutdown()
    }

    func testShutdownCancelsQueuedAndCooperativeRunningJobs() async throws {
        let system = EngineJobSystem(configuration: try XCTUnwrap(
            EngineJobSystemConfiguration(maximumConcurrentJobs: 1, maximumQueuedJobs: 2,
                                         activeProcessorCount: 1)))
        let gate = JobGate()
        let firstStarted = expectation(description: "running job started")
        let running = try system.submit(estimatedMemoryBytes: 1) {
            firstStarted.fulfill()
            await gate.pause()
            try Task.checkCancellation()
            return 1
        }
        await fulfillment(of: [firstStarted], timeout: 3)
        let queued = try system.submit(estimatedMemoryBytes: 1) { 2 }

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
        let shutdownCompleted = await shutdown.value
        XCTAssertTrue(shutdownCompleted)

        let metrics = system.metrics
        XCTAssertEqual(metrics.queuedJobCount, 0)
        XCTAssertEqual(metrics.runningJobCount, 0)
        XCTAssertEqual(metrics.cancelledCount, 2)
        XCTAssertThrowsError(try system.submit(estimatedMemoryBytes: 1) { 3 }) {
            XCTAssertEqual($0 as? EngineJobSystemError, .alreadyShutDown)
        }
    }

    func testStopAdmissionAndBoundedDrainRetainNonCooperativeWorkUntilItReturns() async throws {
        let system = EngineJobSystem(configuration: try XCTUnwrap(
            EngineJobSystemConfiguration(maximumConcurrentJobs: 1, maximumQueuedJobs: 1,
                                         activeProcessorCount: 1)))
        let gate = JobGate()
        let started = expectation(description: "non-cooperative work started")
        let running = try system.submit(estimatedMemoryBytes: 1) {
            started.fulfill()
            await gate.pause()
            return 1
        }
        await fulfillment(of: [started], timeout: 3)
        let queued = try system.submit(estimatedMemoryBytes: 1) { 2 }

        system.stopAdmission()
        XCTAssertThrowsError(try system.submit(estimatedMemoryBytes: 1) { 3 }) {
            XCTAssertEqual($0 as? EngineJobSystemError, .alreadyShutDown)
        }
        do {
            _ = try await queued.value()
            XCTFail("queued work survived stop-admission")
        } catch is CancellationError {
            // Queued work is retired immediately.
        }
        for _ in 0..<4 {
            let timedOut = await system.drain(timeout: 0.01)
            XCTAssertEqual(timedOut, .timedOut(runningJobCount: 1))
            XCTAssertEqual(system.pendingDrainWaiterCount, 0)
        }
        XCTAssertEqual(system.drainCompletionObserverCount, 1)
        XCTAssertEqual(system.metrics.runningJobCount, 1)
        XCTAssertEqual(system.metrics.queuedJobCount, 0)

        await gate.release()
        do {
            _ = try await running.value()
            XCTFail("canceled running work returned a value")
        } catch is CancellationError {
            // Cancellation is checked after the supplied operation returns.
        }
        let drained = await system.drain(timeout: 2)
        XCTAssertEqual(drained, .drained)
        XCTAssertEqual(system.metrics.runningJobCount, 0)
        XCTAssertEqual(system.metrics.cancelledCount, 2)
    }

    func testMultipleDrainWaitersResumeAfterTheSameJobRetires() async throws {
        let system = EngineJobSystem(configuration: try XCTUnwrap(
            EngineJobSystemConfiguration(maximumConcurrentJobs: 1, maximumQueuedJobs: 1,
                                         activeProcessorCount: 1)))
        let gate = JobGate()
        let started = expectation(description: "job started")
        let handle = try system.submit(estimatedMemoryBytes: 1) {
            started.fulfill()
            await gate.pause()
            return 1
        }
        await fulfillment(of: [started], timeout: 3)
        system.stopAdmission()

        let waiters = (0..<8).map { _ in Task { await system.drain(timeout: 2) } }
        await Task.yield()
        await gate.release()
        do {
            _ = try await handle.value()
            XCTFail("stopped job returned a value")
        } catch is CancellationError {
            // Expected after the gated operation returns.
        }
        for waiter in waiters {
            let result = await waiter.value
            XCTAssertEqual(result, .drained)
        }
        XCTAssertEqual(system.metrics.runningJobCount, 0)
    }

    func testPriorityDispatchAndReservedQueueSlots() async throws {
        actor Recorder {
            private(set) var order = [Int]()
            func record(_ index: Int) { order.append(index) }
        }
        var configuration = try XCTUnwrap(EngineJobSystemConfiguration(
            maximumConcurrentJobs: 1, maximumQueuedJobs: 7,
            reservedUserInitiatedQueueSlots: 2, activeProcessorCount: 1))
        configuration.prioritizesQoS = true
        let system = EngineJobSystem(configuration: configuration)
        let gate = JobGate()
        let started = expectation(description: "blocker started")
        let blocker = try system.submit(estimatedMemoryBytes: 1) {
            started.fulfill()
            await gate.pause()
        }
        await fulfillment(of: [started], timeout: 3)
        let recorder = Recorder()
        var jobs = [EngineJobHandle<Void>]()
        for index in 0..<5 {
            jobs.append(try system.submit(qos: .background, estimatedMemoryBytes: 1) {
                await recorder.record(index)
            })
        }
        XCTAssertThrowsError(try system.submit(qos: .utility, estimatedMemoryBytes: 1) {}) {
            XCTAssertEqual($0 as? EngineJobSystemError, .queueFull(limit: 5))
        }
        for index in 5..<7 {
            jobs.append(try system.submit(qos: .userInitiated, estimatedMemoryBytes: 1) {
                await recorder.record(index)
            })
        }
        XCTAssertThrowsError(try system.submit(qos: .userInitiated, estimatedMemoryBytes: 1) {}) {
            XCTAssertEqual($0 as? EngineJobSystemError, .queueFull(limit: 7))
        }
        jobs[5].cancel()
        jobs.append(try system.submit(qos: .userInitiated, estimatedMemoryBytes: 1) {
            await recorder.record(7)
        })
        await gate.release()
        try await blocker.value()
        for (index, job) in jobs.enumerated() {
            do {
                try await job.value()
                XCTAssertNotEqual(index, 5)
            } catch is CancellationError {
                XCTAssertEqual(index, 5)
            }
        }
        let order = await recorder.order
        XCTAssertEqual(order.count, 7)
        XCTAssertEqual(Array(order.prefix(2)), [6, 7])
        XCTAssertEqual(order[2], 0)
        XCTAssertEqual(Array(order.suffix(4)), [1, 2, 3, 4])
        XCTAssertEqual(system.metrics.reservedMemoryBytes, 0)
        await system.shutdown()
    }

    func testUnblockedJobsKeepSubmissionOrderAcrossQoSAndArbitraryCancellation() async throws {
        actor Recorder {
            private(set) var order = [Int]()
            func record(_ index: Int) { order.append(index) }
        }
        let system = EngineJobSystem(configuration: try XCTUnwrap(EngineJobSystemConfiguration(
            maximumConcurrentJobs: 1, maximumQueuedJobs: 256, activeProcessorCount: 1)))
        let gate = JobGate()
        let blocker = try system.submit(estimatedMemoryBytes: 1) { await gate.pause() }
        let recorder = Recorder()
        var jobs: [EngineJobHandle<Void>] = []
        for i in 0..<256 {
            // Duplicate prerequisites must never enqueue the same child twice.
            let dependencies = i.isMultiple(of: 2) ? [blocker.dependency, blocker.dependency] : []
            jobs.append(try system.submit(qos: i.isMultiple(of: 3) ? .background : .userInitiated,
                                          dependencies: dependencies, estimatedMemoryBytes: 1) {
                await recorder.record(i)
            })
        }
        XCTAssertThrowsError(try system.submit(estimatedMemoryBytes: 1) {}) {
            XCTAssertEqual($0 as? EngineJobSystemError, .queueFull(limit: 256))
        }
        let cancelled = (0..<97).map { ($0 * 73 + 1) % 256 }
        for i in cancelled { jobs[i].cancel() }
        XCTAssertEqual(system.metrics.reservedMemoryBytes, 257 - cancelled.count)
        await gate.release()
        for (i, job) in jobs.enumerated() {
            do {
                try await job.value()
                XCTAssertFalse(cancelled.contains(i))
            } catch is CancellationError {
                XCTAssertTrue(cancelled.contains(i))
            }
        }
        await system.shutdown()
        let order = await recorder.order
        XCTAssertEqual(order, (0..<256).filter { !cancelled.contains($0) })
        XCTAssertEqual(system.metrics.reservedMemoryBytes, 0)
        XCTAssertEqual(system.metrics.cancelledCount, UInt64(cancelled.count))
    }

    func testCancellationPropagatesThroughDiamondAndDeepChainWithoutRunningChildren() async throws {
        let system = EngineJobSystem(configuration: try XCTUnwrap(EngineJobSystemConfiguration(
            maximumConcurrentJobs: 1, maximumQueuedJobs: 4100, activeProcessorCount: 1)))
        let gate = JobGate()
        let blocker = try system.submit(estimatedMemoryBytes: 1) { await gate.pause() }
        let root = try system.submit(estimatedMemoryBytes: 1) {}
        let first = try system.submit(dependencies: [root.dependency], estimatedMemoryBytes: 1) {}
        let second = try system.submit(dependencies: [root.dependency], estimatedMemoryBytes: 1) {}
        let join = try system.submit(dependencies: [second.dependency, first.dependency],
                                     estimatedMemoryBytes: 1) {}
        var leaf = join
        for _ in 0..<4096 {
            leaf = try system.submit(dependencies: [leaf.dependency], estimatedMemoryBytes: 1) {}
        }
        root.cancel()
        XCTAssertEqual(system.metrics.queuedJobCount, 0)
        XCTAssertEqual(system.metrics.reservedMemoryBytes, 1)
        XCTAssertEqual(system.metrics.failedCount, 4099)
        let late = try system.submit(dependencies: [join.dependency], estimatedMemoryBytes: 1) {}
        await gate.release()
        try await blocker.value()
        for (job, parent) in [(join, second), (late, join)] {
            do {
                try await job.value()
                XCTFail("Dependent ran after cancellation")
            } catch let error as EngineJobSystemError {
                XCTAssertEqual(error, .dependencyFailed(jobIdentifier: parent.identifier))
            }
        }
        await system.shutdown()
        XCTAssertEqual(system.metrics.succeededCount, 1)
        XCTAssertEqual(system.metrics.failedCount, 4100)
        XCTAssertEqual(system.metrics.reservedMemoryBytes, 0)
    }

    func testFailedDependentReleasesCapturedOwnerOutsideSchedulerLock() async throws {
        final class Probe: Sendable {
            let callback: @Sendable () -> Void
            init(_ callback: @escaping @Sendable () -> Void) { self.callback = callback }
            deinit { callback() }
        }
        let system = EngineJobSystem(configuration: try XCTUnwrap(EngineJobSystemConfiguration(
            maximumConcurrentJobs: 1, maximumQueuedJobs: 2, activeProcessorCount: 1)))
        let gate = JobGate()
        let blocker = try system.submit(estimatedMemoryBytes: 1) { await gate.pause() }
        let root = try system.submit(estimatedMemoryBytes: 1) {}
        let released = expectation(description: "failed job released its capture")
        let onRelease: @Sendable () -> Void = {
            let completed = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                _ = system.metrics
                completed.signal()
            }
            XCTAssertEqual(completed.wait(timeout: .now() + 2), .success)
            released.fulfill()
        }
        let dependent = try system.submit(dependencies: [root.dependency], estimatedMemoryBytes: 1) {
            [probe = Probe(onRelease)] in
            withExtendedLifetime(probe) {}
        }
        root.cancel()
        await fulfillment(of: [released], timeout: 3)
        await gate.release()
        try await blocker.value()
        await system.shutdown()
        do {
            try await dependent.value()
            XCTFail("Expected dependency failure")
        } catch let error as EngineJobSystemError {
            XCTAssertEqual(error, .dependencyFailed(jobIdentifier: root.identifier))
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
