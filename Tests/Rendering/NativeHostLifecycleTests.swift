import Foundation
import AegisCore
import XCTest
@testable import AegisPlatform

private enum StartupFailure: Error, Equatable, Sendable { case injected(String) }

private enum CommitAttemptOutcome: Equatable, Sendable {
    case completed(Bool)
    case failed(StartupFailure)
    case unexpected(String)
}

private final class CommitAttemptResult: @unchecked Sendable {
    private let lock = NSLock()
    private var didStart = false
    private var storedOutcome: CommitAttemptOutcome?

    func markStarted() {
        lock.withLock { didStart = true }
    }

    var hasStarted: Bool {
        lock.withLock { didStart }
    }

    func record(_ outcome: CommitAttemptOutcome) {
        lock.withLock { storedOutcome = outcome }
    }

    var outcome: CommitAttemptOutcome? {
        lock.withLock { storedOutcome }
    }
}

@MainActor
final class NativeHostLifecycleTests: XCTestCase {
    private final class MarkerResource {}

    func testSubsystemStartupFailuresRollBackThroughTheGenericHostRoute() async throws {
        let stages = ["sector-jobs", "physics", "renderer"]
        for failedStage in stages {
            let events = EventLog()
            let graph = stages.enumerated().map { index, identifier in
                EngineSubsystem(identifier: identifier,
                                dependencies: index == 0 ? [] : [stages[index - 1]],
                                start: {
                    events.append("+\(identifier)")
                    if identifier == failedStage { throw StartupFailure.injected(identifier) }
                }, stop: { events.append("-\(identifier)") })
            }
            let runtime = try makeRuntime(graph: graph)
            let lifecycle = NativeHostLifecycle(runtime: runtime)

            XCTAssertThrowsError(try lifecycle.start()) { error in
                let failure = error as? EngineSubsystemStartFailure
                XCTAssertEqual(failure?.subsystemIdentifier, failedStage)
                XCTAssertEqual(failure?.underlyingError as? StartupFailure, .injected(failedStage))
            }
            let failedIndex = try XCTUnwrap(stages.firstIndex(of: failedStage))
            var expected = stages.prefix(failedIndex + 1).map { "+\($0)" }
            expected += stages[...failedIndex].reversed().map { "-\($0)" }
            XCTAssertEqual(events.values, expected)
            XCTAssertEqual(runtime.state, .created)
            XCTAssertEqual(runtime.ownedResourceCount, 0)

            let result = await lifecycle.shutdown(timeout: 1)
            guard case .stopped = result else {
                XCTFail("failed startup did not leave an empty host lifecycle to shut down")
                continue
            }
            XCTAssertEqual(events.values, expected)
        }
    }

    func testFailedCommandClosesRuntimeWithoutCallingUserCancellationOnTheCompletionThread() async throws {
        let runtime = try makeRuntime(graph: [])
        let lifecycle = NativeHostLifecycle(runtime: runtime)
        try lifecycle.start()
        let owner = try runtime.retainResource(MarkerResource())
        let gate = JobGate()
        let started = expectation(description: "running job")
        let cancelStarted = expectation(description: "cancellation delivery")
        let resumeCancellation = DispatchSemaphore(value: 0)
        defer { resumeCancellation.signal() }
        let job = try runtime.submitJob(estimatedMemoryBytes: 1) {
            await withTaskCancellationHandler {
                started.fulfill()
                await gate.pause()
            } onCancel: {
                cancelStarted.fulfill()
                // Model an uncooperative cancellation handler, with an escape
                // deadline so a broken synchronous delivery fails the test.
                _ = resumeCancellation.wait(timeout: .now() + 2)
            }
        }
        await fulfillment(of: [started], timeout: 3)
        let queued = try runtime.submitJob(estimatedMemoryBytes: 1) { 9 }
        let frames = lifecycle.submissions
        let patient = try XCTUnwrap(frames.reserve())
        let failed = try XCTUnwrap(frames.reserve())
        let reserved = try XCTUnwrap(frames.reserve())
        XCTAssertTrue(frames.submit(patient))
        XCTAssertTrue(frames.submit(failed))
        XCTAssertFalse(frames.failGPUCompletion(reserved))
        XCTAssertNil(runtime.faultReceipt)
        let start = ContinuousClock.now
        let accepted = await Task.detached { frames.failGPUCompletion(failed) }.value
        XCTAssertTrue(accepted)
        XCTAssertLessThan(start.duration(to: .now), .seconds(1))
        XCTAssertFalse(frames.failGPUCompletion(failed))
        XCTAssertFalse(frames.submit(reserved))
        XCTAssertEqual(runtime.state, .stopping)
        XCTAssertEqual(runtime.jobMetrics?.queuedJobCount, 0)
        let first = try XCTUnwrap(runtime.faultReceipt)
        XCTAssertEqual(first.firstFault, .init(domain: .rendering, cause: .commandFailed))
        XCTAssertEqual(first.stateAtFirstFault, .running)
        XCTAssertEqual(first.registeredResourcesAtFirstFault, 1)
        XCTAssertEqual(first.drainOutcome, .notObserved)
        var clock = FixedStepClock(configuration: runtime.configuration.fixedStepClock)
        XCTAssertThrowsError(try runtime.advance(clock: &clock, elapsedSeconds: 1 / 60))
        XCTAssertThrowsError(try runtime.retainResource(MarkerResource()))
        XCTAssertThrowsError(try runtime.submitJob(estimatedMemoryBytes: 1) { 3 })
        await fulfillment(of: [cancelStarted], timeout: 3)
        _ = await lifecycle.shutdown(timeout: 0.01)
        let blocked = try XCTUnwrap(lifecycle.shutdownReceipt)
        XCTAssertEqual(blocked.stage, .frames)
        XCTAssertEqual(blocked.wait, .timedOut)
        XCTAssertTrue(blocked.observedGPUFailure)
        XCTAssertEqual(blocked.pendingFrames, 1)
        XCTAssertEqual(blocked.runtimeFault, first)
        XCTAssertNotNil(owner.resource)
        XCTAssertTrue(frames.failGPUCompletion(patient))
        _ = await lifecycle.shutdown(timeout: 0.01)
        XCTAssertEqual(lifecycle.shutdownReceipt?.stage, .jobs)
        XCTAssertEqual(lifecycle.shutdownReceipt?.wait, .timedOut)
        XCTAssertNotNil(owner.resource)
        resumeCancellation.signal()
        await gate.release()
        do { try await job.value(); XCTFail("active job published") } catch is CancellationError {}
        do { _ = try await queued.value(); XCTFail("queued job ran") } catch is CancellationError {}
        guard case let .stopped(released, metrics, _) = await lifecycle.shutdown(timeout: 3) else {
            return XCTFail("shutdown did not finish")
        }
        XCTAssertEqual(released, 1)
        XCTAssertNil(owner.resource)
        XCTAssertEqual(metrics.retiredCount, 2)
        let final = try XCTUnwrap(lifecycle.shutdownReceipt)
        XCTAssertEqual(final.stage, .stopped)
        XCTAssertEqual(final.wait, .drained)
        XCTAssertEqual(final.registeredResources, 0)
        XCTAssertEqual(final.runtimeFault?.firstFault, first.firstFault)
        XCTAssertEqual(final.runtimeFault?.state, .stopped)
        XCTAssertEqual(final.runtimeFault?.drainOutcome, .drained)
        _ = await lifecycle.shutdown(timeout: 0)
        XCTAssertEqual(lifecycle.shutdownReceipt, final)
        for receipt in [blocked, final] {
            let data = try JSONEncoder().encode(receipt)
            XCTAssertLessThanOrEqual(data.count, 1024)
            let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(Set(fields.keys), ["schemaVersion", "stage", "wait", "pendingFrames",
                                               "runningJobs", "queuedJobs", "registeredResources",
                                               "observedGPUFailure", "runtimeFault"])
        }

        let freshRuntime = try makeRuntime(graph: [])
        let fresh = NativeHostLifecycle(runtime: freshRuntime)
        try fresh.start()
        let next = try XCTUnwrap(fresh.submissions.reserve())
        XCTAssertTrue(fresh.submissions.submit(next))
        XCTAssertFalse(fresh.submissions.failGPUCompletion(failed))
        XCTAssertNil(freshRuntime.faultReceipt)
        fresh.submissions.complete(next)
        guard case .stopped = await fresh.shutdown(timeout: 3) else { return XCTFail("fresh shutdown") }
        XCTAssertEqual(fresh.shutdownReceipt?.observedGPUFailure, false)
        XCTAssertNil(fresh.shutdownReceipt?.runtimeFault)
    }

    func testFailureDuringShutdownKeepsTheOriginalRuntimeReason() async throws {
        let runtime = try makeRuntime(graph: [])
        let lifecycle = NativeHostLifecycle(runtime: runtime)
        try lifecycle.start()
        let ticket = try XCTUnwrap(lifecycle.submissions.reserve())
        XCTAssertTrue(lifecycle.submissions.submit(ticket))
        let reason = EngineRuntimeFault(domain: .storage, cause: .unavailable)
        runtime.containFault(reason)
        lifecycle.stopAdmission()
        XCTAssertTrue(lifecycle.submissions.failGPUCompletion(ticket))
        guard case .stopped = await lifecycle.shutdown(timeout: 3) else { return XCTFail("retirement") }
        XCTAssertEqual(lifecycle.shutdownReceipt?.runtimeFault?.firstFault, reason)
        XCTAssertEqual(lifecycle.shutdownReceipt?.observedGPUFailure, true)
    }

    func testStalledFrameBoundsShutdownWaitsAndRetainsResourcesThroughCancellation() async throws {
        let runtime = try makeRuntime(graph: [])
        let lifecycle = NativeHostLifecycle(runtime: runtime)
        try lifecycle.start()
        let handle = try runtime.retainResource(MarkerResource())
        let frames = lifecycle.submissions
        let frame = try XCTUnwrap(frames.reserve())
        XCTAssertTrue(frames.submit(frame))
        let failed = try XCTUnwrap(frames.reserve())
        XCTAssertTrue(frames.submit(failed))
        XCTAssertTrue(frames.failGPUCompletion(failed))

        func expectWaiters(_ count: Int) async {
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while frames.pendingRetirementWaiterCount != count && ContinuousClock.now < deadline {
                await Task.yield()
            }
            XCTAssertEqual(frames.pendingRetirementWaiterCount, count)
        }

        var waits = (0..<64).map { _ in Task { await lifecycle.shutdown(timeout: 20) } }
        await expectWaiters(64)
        let start = ContinuousClock.now
        let overflow = await lifecycle.shutdown(timeout: 3)
        XCTAssertLessThan(start.duration(to: .now), .seconds(2))
        XCTAssertEqual(overflow, .waitingForFrames(frames.metrics))
        XCTAssertEqual(lifecycle.shutdownReceipt?.wait, .tooManyWaiters)

        let cancelled = waits.removeLast()
        let cancellationStart = ContinuousClock.now
        cancelled.cancel()
        let cancelledResult = await cancelled.value
        guard case .waitingForFrames = cancelledResult else {
            return XCTFail("Cancelled caller should have returned before retirement")
        }
        XCTAssertEqual(lifecycle.shutdownReceipt?.wait, .cancelled)
        await expectWaiters(63)
        waits.append(Task { await lifecycle.shutdown(timeout: 20) })
        await expectWaiters(64)
        XCTAssertLessThan(cancellationStart.duration(to: .now), .seconds(2))
        XCTAssertEqual(frames.retirementObserverRegistrationCount, 1)
        XCTAssertEqual(frames.pending, 1)
        XCTAssertNotNil(handle.resource)

        frames.complete(frame)
        for wait in waits {
            guard case let .stopped(released, metrics, _) = await wait.value else {
                return XCTFail("Expected retirement after the final callback")
            }
            XCTAssertEqual(released, 1)
            XCTAssertEqual(metrics.retiredCount, 2)
        }
        XCTAssertEqual(frames.pendingRetirementWaiterCount, 0)
        XCTAssertNil(handle.resource)
    }

    func testConcurrentShutdownWaitersShareTheOriginalReleaseCount() async throws {
        let runtime = try makeRuntime(graph: [])
        let lifecycle = NativeHostLifecycle(runtime: runtime)
        try lifecycle.start()
        let handle = try runtime.retainResource(MarkerResource())
        let frame = try XCTUnwrap(lifecycle.submissions.reserve())
        XCTAssertTrue(lifecycle.submissions.submit(frame))

        let first = Task { await lifecycle.shutdown(timeout: 5) }
        let second = Task { await lifecycle.shutdown(timeout: 5) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while lifecycle.submissions.pendingRetirementWaiterCount < 2 && ContinuousClock.now < deadline {
            await Task.yield()
        }
        XCTAssertEqual(lifecycle.submissions.pendingRetirementWaiterCount, 2)
        XCTAssertNotNil(handle.resource)
        lifecycle.submissions.complete(frame)
        let results = await [first.value, second.value, lifecycle.shutdown(timeout: 1)]
        for result in results {
            guard case let .stopped(released, _, _) = result else {
                return XCTFail("Expected completed shutdown")
            }
            XCTAssertEqual(released, 1)
        }
        XCTAssertNil(handle.resource)
    }

    func testFrameAdmissionJobDrainAndResourceReleaseFollowHostShutdownOrder() async throws {
        let events = EventLog()
        let runtime = try makeRuntime(graph: [
            EngineSubsystem(identifier: "sector-jobs", start: { events.append("+sector-jobs") },
                            stop: { events.append("-sector-jobs") }),
            EngineSubsystem(identifier: "physics", dependencies: ["sector-jobs"],
                            start: { events.append("+physics") }, stop: { events.append("-physics") }),
            EngineSubsystem(identifier: "renderer", dependencies: ["physics"],
                            start: { events.append("+renderer") }, stop: { events.append("-renderer") })
        ])
        let lifecycle = NativeHostLifecycle(runtime: runtime)
        try lifecycle.start()

        weak var weakMarker: MarkerResource?
        let resourceHandle: EngineResourceHandle<MarkerResource>
        do {
            let marker = MarkerResource()
            weakMarker = marker
            resourceHandle = try runtime.retainResource(marker)
        }

        let frame = try XCTUnwrap(lifecycle.submissions.reserve())
        XCTAssertTrue(lifecycle.submissions.submit(frame))
        let gate = JobGate()
        let jobStarted = expectation(description: "load job started")
        let job = try runtime.submitJob(estimatedMemoryBytes: 1) {
            jobStarted.fulfill()
            await gate.pause()
            return 1
        }
        await fulfillment(of: [jobStarted], timeout: 3)

        lifecycle.stopAdmission()
        XCTAssertEqual(runtime.state, .stopping)
        XCTAssertTrue(lifecycle.submissions.metrics.isClosed)
        XCTAssertNil(lifecycle.submissions.reserve())
        var clock = FixedStepClock(configuration: runtime.configuration.fixedStepClock)
        XCTAssertThrowsError(try runtime.advance(clock: &clock, elapsedSeconds: 1.0 / 60.0)) {
            XCTAssertEqual($0 as? EngineRuntimeError,
                           .invalidState(operation: .advanceClock, currentState: .stopping))
        }
        XCTAssertThrowsError(try runtime.submitJob(estimatedMemoryBytes: 1) { 2 }) {
            XCTAssertEqual($0 as? EngineRuntimeError,
                           .invalidState(operation: .submitJob, currentState: .stopping))
        }
        XCTAssertThrowsError(try runtime.retainResource(MarkerResource())) {
            XCTAssertEqual($0 as? EngineRuntimeError,
                           .invalidState(operation: .retainResource, currentState: .stopping))
        }

        let waitingForFrame = await lifecycle.shutdown(timeout: 0.01)
        guard case let .waitingForFrames(frameMetrics) = waitingForFrame else {
            XCTFail("host released runtime before its committed frame retired")
            return
        }
        XCTAssertEqual(frameMetrics.pendingCount, 1)
        XCTAssertEqual(runtime.ownedResourceCount, 1)
        resourceHandle.release()
        XCTAssertNotNil(weakMarker)
        XCTAssertEqual(events.values, ["+sector-jobs", "+physics", "+renderer"])

        lifecycle.submissions.complete(frame)
        let waitingForJob = await lifecycle.shutdown(timeout: 0.01)
        guard case let .waitingForJobs(runningJobCount, metrics) = waitingForJob else {
            XCTFail("host did not retain owners while a canceled loader was still running")
            return
        }
        XCTAssertEqual(runningJobCount, 1)
        XCTAssertEqual(metrics?.queuedJobCount, 0)
        XCTAssertEqual(runtime.ownedResourceCount, 1)
        XCTAssertNotNil(weakMarker)
        XCTAssertEqual(events.values, ["+sector-jobs", "+physics", "+renderer"])

        await gate.release()
        do {
            _ = try await job.value()
            XCTFail("stopped job returned a value")
        } catch is CancellationError {
            // The runtime retires the job after its non-cooperative loader returns.
        }

        let stopped = await lifecycle.shutdown(timeout: 2)
        guard case let .stopped(releasedResourceCount, frameMetrics, jobMetrics) = stopped else {
            XCTFail("host did not finish after both frame and job retirement")
            return
        }
        XCTAssertEqual(releasedResourceCount, 1)
        XCTAssertEqual(runtime.state, .stopped)
        XCTAssertEqual(events.values, ["+sector-jobs", "+physics", "+renderer",
                                       "-renderer", "-physics", "-sector-jobs"])
        XCTAssertEqual(runtime.ownedResourceCount, 0)
        XCTAssertNil(resourceHandle.resource)
        XCTAssertNil(weakMarker)
        XCTAssertEqual(frameMetrics.submittedCount, 1)
        XCTAssertEqual(frameMetrics.retiredCount, 1)
        XCTAssertEqual(frameMetrics.rejectedCount, 1)
        XCTAssertEqual(jobMetrics?.submittedCount, 1)
        XCTAssertEqual(jobMetrics?.cancelledCount, 1)
        XCTAssertEqual(jobMetrics?.runningJobCount, 0)
        XCTAssertEqual(jobMetrics?.queuedJobCount, 0)

        let repeated = await lifecycle.shutdown(timeout: 2)
        XCTAssertEqual(repeated, stopped)
    }

    func testFailedFrameCommitRetiresTicketBeforeHostReleasesResources() async throws {
        let runtime = try makeRuntime(graph: [])
        let lifecycle = NativeHostLifecycle(runtime: runtime)
        try lifecycle.start()
        let resource = try runtime.retainResource(MarkerResource())
        let frame = try XCTUnwrap(lifecycle.submissions.reserve())

        XCTAssertThrowsError(try lifecycle.submissions.submit(frame, committing: {
            throw StartupFailure.injected("frame-commit")
        })) { error in
            XCTAssertEqual(error as? StartupFailure, .injected("frame-commit"))
        }

        let stopped = await lifecycle.shutdown(timeout: 1)
        guard case let .stopped(releasedResourceCount, frames, jobs) = stopped else {
            XCTFail("a rejected command commit left host shutdown waiting for a callback that cannot run")
            return
        }
        XCTAssertEqual(releasedResourceCount, 1)
        XCTAssertNil(resource.resource)
        XCTAssertEqual(runtime.state, .stopped)
        XCTAssertEqual(frames.pendingCount, 0)
        XCTAssertEqual(frames.submittedCount, 0)
        XCTAssertEqual(frames.retiredCount, 0)
        XCTAssertEqual(frames.failedCommitCount, 1)
        XCTAssertEqual(frames.rejectedCount, 0)
        XCTAssertEqual(jobs?.runningJobCount, 0)
    }

    func testShutdownRetainsFrameAndResourceWhileCommitIsInProgress() async throws {
        let runtime = try makeRuntime(graph: [])
        let lifecycle = NativeHostLifecycle(runtime: runtime)
        try lifecycle.start()
        let resource = try runtime.retainResource(MarkerResource())
        let frame = try XCTUnwrap(lifecycle.submissions.reserve())
        let submissions = lifecycle.submissions
        let commitStarted = expectation(description: "frame commit began")
        let allowCommitToFail = DispatchSemaphore(value: 0)
        let commitFinished = expectation(description: "frame commit finished")
        let commitResult = CommitAttemptResult()

        DispatchQueue.global(qos: .userInitiated).async {
            let outcome: CommitAttemptOutcome
            do {
                let committed = try submissions.submit(frame, committing: {
                    commitResult.markStarted()
                    commitStarted.fulfill()
                    guard allowCommitToFail.wait(timeout: .now() + 10) == .success else {
                        throw StartupFailure.injected("commit-gate-timeout")
                    }
                    throw StartupFailure.injected("frame-commit")
                })
                outcome = .completed(committed)
            } catch let error as StartupFailure {
                outcome = .failed(error)
            } catch {
                outcome = .unexpected(String(describing: error))
            }
            commitResult.record(outcome)
            commitFinished.fulfill()
        }

        await fulfillment(of: [commitStarted], timeout: 10)
        guard commitResult.hasStarted else {
            allowCommitToFail.signal()
            await fulfillment(of: [commitFinished], timeout: 10)
            return
        }

        lifecycle.stopAdmission()
        let draining = await lifecycle.shutdown(timeout: 0)
        guard case let .waitingForFrames(metrics) = draining else {
            allowCommitToFail.signal()
            await fulfillment(of: [commitFinished], timeout: 10)
            XCTFail("host drain completed while the command commit still owned its ticket")
            return
        }
        XCTAssertTrue(metrics.isClosed)
        XCTAssertEqual(metrics.pendingCount, 1)
        XCTAssertEqual(metrics.submittedCount, 0)
        XCTAssertEqual(runtime.state, .stopping)
        XCTAssertEqual(runtime.ownedResourceCount, 1)
        XCTAssertNotNil(resource.resource)

        allowCommitToFail.signal()
        await fulfillment(of: [commitFinished], timeout: 10)
        guard commitResult.outcome != nil else { return }
        XCTAssertEqual(commitResult.outcome, .failed(.injected("frame-commit")))

        let stopped = await lifecycle.shutdown(timeout: 1)
        guard case let .stopped(releasedResourceCount, retired, _) = stopped else {
            XCTFail("shutdown did not complete after the failed commit retired its ticket")
            return
        }
        XCTAssertEqual(releasedResourceCount, 1)
        XCTAssertEqual(retired.pendingCount, 0)
        XCTAssertEqual(retired.failedCommitCount, 1)
        XCTAssertEqual(retired.submittedCount, 0)
        XCTAssertEqual(retired.retiredCount, 0)
        XCTAssertEqual(runtime.state, .stopped)
        XCTAssertEqual(runtime.ownedResourceCount, 0)
        XCTAssertNil(resource.resource)
    }

    func testSuccessfulCommitAfterCloseRetainsResourceUntilSingleCompletion() async throws {
        let runtime = try makeRuntime(graph: [])
        let lifecycle = NativeHostLifecycle(runtime: runtime)
        try lifecycle.start()
        let resource = try runtime.retainResource(MarkerResource())
        let frame = try XCTUnwrap(lifecycle.submissions.reserve())
        let submissions = lifecycle.submissions
        let commitStarted = expectation(description: "frame commit began")
        let allowCommitToSucceed = DispatchSemaphore(value: 0)
        let commitFinished = expectation(description: "frame commit finished")
        let commitResult = CommitAttemptResult()

        DispatchQueue.global(qos: .userInitiated).async {
            let outcome: CommitAttemptOutcome
            do {
                let committed = try submissions.submit(frame, committing: {
                    commitResult.markStarted()
                    commitStarted.fulfill()
                    guard allowCommitToSucceed.wait(timeout: .now() + 10) == .success else {
                        throw StartupFailure.injected("commit-gate-timeout")
                    }
                })
                outcome = .completed(committed)
            } catch let error as StartupFailure {
                outcome = .failed(error)
            } catch {
                outcome = .unexpected(String(describing: error))
            }
            commitResult.record(outcome)
            commitFinished.fulfill()
        }

        await fulfillment(of: [commitStarted], timeout: 10)
        guard commitResult.hasStarted else {
            allowCommitToSucceed.signal()
            await fulfillment(of: [commitFinished], timeout: 10)
            return
        }

        lifecycle.stopAdmission()
        let draining = await lifecycle.shutdown(timeout: 0)
        guard case let .waitingForFrames(metrics) = draining else {
            allowCommitToSucceed.signal()
            await fulfillment(of: [commitFinished], timeout: 10)
            XCTFail("host drain completed while the command commit still owned its ticket")
            return
        }
        XCTAssertTrue(metrics.isClosed)
        XCTAssertEqual(metrics.pendingCount, 1)
        XCTAssertEqual(metrics.submittedCount, 0)
        XCTAssertEqual(runtime.state, .stopping)
        XCTAssertEqual(runtime.ownedResourceCount, 1)
        XCTAssertNotNil(resource.resource)

        allowCommitToSucceed.signal()
        await fulfillment(of: [commitFinished], timeout: 10)
        guard commitResult.outcome != nil else { return }
        XCTAssertEqual(commitResult.outcome, .completed(true))

        let waitingForCompletion = await lifecycle.shutdown(timeout: 0)
        guard case let .waitingForFrames(submitted) = waitingForCompletion else {
            XCTFail("successful commit must remain owned until its completion callback")
            return
        }
        XCTAssertEqual(submitted.pendingCount, 1)
        XCTAssertEqual(submitted.submittedCount, 1)
        XCTAssertEqual(runtime.ownedResourceCount, 1)
        XCTAssertNotNil(resource.resource)

        lifecycle.submissions.complete(frame)
        lifecycle.submissions.complete(frame)
        let stopped = await lifecycle.shutdown(timeout: 1)
        guard case let .stopped(releasedResourceCount, retired, _) = stopped else {
            XCTFail("shutdown did not finish after the completion callback retired the frame")
            return
        }
        XCTAssertEqual(releasedResourceCount, 1)
        XCTAssertEqual(retired.pendingCount, 0)
        XCTAssertEqual(retired.submittedCount, 1)
        XCTAssertEqual(retired.retiredCount, 1)
        XCTAssertEqual(retired.failedCommitCount, 0)
        XCTAssertEqual(runtime.state, .stopped)
        XCTAssertEqual(runtime.ownedResourceCount, 0)
        XCTAssertNil(resource.resource)
    }

    func testRepeatedHostRestartAndLateFrameCompletionRemainSessionScoped() async throws {
        let configuration = try XCTUnwrap(EngineJobSystemConfiguration(
            maximumConcurrentJobs: 1, maximumQueuedJobs: 2, activeProcessorCount: 1))

        for _ in 0..<8 {
            let runtime = EngineRuntime(configuration: .nativeLab, jobSystemConfiguration: configuration)
            let lifecycle = NativeHostLifecycle(runtime: runtime)
            try lifecycle.start()
            let handle = try runtime.retainResource(MarkerResource())
            let frame = try XCTUnwrap(lifecycle.submissions.reserve())
            XCTAssertTrue(lifecycle.submissions.submit(frame))
            let timedOut = await lifecycle.shutdown(timeout: 0.01)
            guard case .waitingForFrames = timedOut else {
                XCTFail("committed frame should keep the session alive")
                continue
            }
            XCTAssertEqual(runtime.ownedResourceCount, 1)
            lifecycle.submissions.complete(frame)
            let stopped = await lifecycle.shutdown(timeout: 2)
            guard case let .stopped(releasedCount, frameMetrics, jobs) = stopped else {
                XCTFail("session failed to retire after its frame completed")
                continue
            }
            XCTAssertEqual(releasedCount, 1)
            XCTAssertNil(handle.resource)
            XCTAssertEqual(runtime.ownedResourceCount, 0)
            XCTAssertEqual(frameMetrics.submittedCount, 1)
            XCTAssertEqual(frameMetrics.retiredCount, 1)
            XCTAssertEqual(jobs?.runningJobCount, 0)
        }

        let oldRuntime = EngineRuntime(configuration: .nativeLab, jobSystemConfiguration: configuration)
        let oldLifecycle = NativeHostLifecycle(runtime: oldRuntime)
        try oldLifecycle.start()
        let oldFrame = try XCTUnwrap(oldLifecycle.submissions.reserve())
        XCTAssertTrue(oldLifecycle.submissions.submit(oldFrame))
        XCTAssertFalse(oldLifecycle.submissions.canReplaceTargetGeneration)
        oldLifecycle.stopAdmission()
        XCTAssertFalse(oldLifecycle.submissions.canReplaceTargetGeneration)
        XCTAssertNil(oldLifecycle.submissions.reserve())

        let newRuntime = EngineRuntime(configuration: .nativeLab, jobSystemConfiguration: configuration)
        let newLifecycle = NativeHostLifecycle(runtime: newRuntime)
        try newLifecycle.start()
        let newFrame = try XCTUnwrap(newLifecycle.submissions.reserve())
        XCTAssertTrue(newLifecycle.submissions.submit(newFrame))

        oldLifecycle.submissions.complete(oldFrame)
        XCTAssertEqual(oldLifecycle.submissions.metrics.pendingCount, 0)
        XCTAssertTrue(oldLifecycle.submissions.canReplaceTargetGeneration)
        XCTAssertEqual(newLifecycle.submissions.metrics.pendingCount, 1)
        newLifecycle.submissions.complete(newFrame)

        guard case .stopped = await oldLifecycle.shutdown(timeout: 2),
              case .stopped = await newLifecycle.shutdown(timeout: 2) else {
            XCTFail("both isolated host sessions should shut down")
            return
        }
    }

    func testNativeSnapshotSessionConfigurationsAreAppliedAndEnforcedWithoutAWindow() async throws {
        let configurations = try [
            makeConfiguration(stepInterval: 0.125, maximumElapsed: 0.75,
                              maximumSteps: 2, maximumResources: 1),
            makeConfiguration(stepInterval: 0.25, maximumElapsed: 1.0,
                              maximumSteps: 3, maximumResources: 3)
        ]

        for (index, configuration) in configurations.enumerated() {
            let events = EventLog()
            let renderer = EngineSubsystem(identifier: "renderer", start: {
                events.append("+renderer")
                if index == 0 && events.values.count == 1 {
                    throw StartupFailure.injected("renderer")
                }
            }, stop: { events.append("-renderer") })
            let runtime = try makeNativeSnapshotRuntime(configuration: configuration,
                                                        rendererSubsystem: renderer)
            XCTAssertEqual(runtime.configuration, configuration)
            let lifecycle = NativeHostLifecycle(runtime: runtime)

            if index == 0 {
                XCTAssertThrowsError(try lifecycle.start()) { error in
                    let failure = error as? EngineSubsystemStartFailure
                    XCTAssertEqual(failure?.subsystemIdentifier, "renderer")
                    XCTAssertEqual(failure?.underlyingError as? StartupFailure, .injected("renderer"))
                }
                XCTAssertEqual(runtime.state, .created)
                XCTAssertEqual(runtime.ownedResourceCount, 0)
                XCTAssertEqual(events.values, ["+renderer", "-renderer"])
            }

            // Startup can retry with the already validated configuration. No window or renderer
            // resource is left behind by the failed first attempt.
            try lifecycle.start()
            XCTAssertEqual(runtime.state, .running)
            XCTAssertEqual(events.values, index == 0
                           ? ["+renderer", "-renderer", "+renderer"]
                           : ["+renderer"])

            var clock = FixedStepClock(configuration: runtime.configuration.fixedStepClock)
            let advance = try runtime.advance(clock: &clock,
                                              elapsedSeconds: configuration.fixedStepClock.maximumElapsedPerAdvance)
            XCTAssertEqual(advance.fixedSteps,
                           configuration.fixedStepClock.maximumStepsPerAdvance)
            XCTAssertEqual(advance.stepLimitDroppedSeconds,
                           index == 0 ? 0.5 : 0.25, accuracy: 0.000_001)

            var incompatibleClock = FixedStepClock()
            XCTAssertThrowsError(try runtime.advance(clock: &incompatibleClock,
                                                     elapsedSeconds: 1.0 / 60.0)) {
                XCTAssertEqual($0 as? EngineRuntimeError, .clockConfigurationMismatch)
            }

            var handles: [EngineResourceHandle<MarkerResource>] = []
            for _ in 0..<configuration.maximumOwnedResources {
                handles.append(try runtime.retainResource(MarkerResource()))
            }
            XCTAssertEqual(runtime.ownedResourceCount, configuration.maximumOwnedResources)
            XCTAssertThrowsError(try runtime.retainResource(MarkerResource())) {
                XCTAssertEqual($0 as? EngineRuntimeError,
                               .ownedResourceLimitReached(limit: configuration.maximumOwnedResources))
            }

            guard case let .stopped(releasedCount, _, _) = await lifecycle.shutdown(timeout: 2) else {
                XCTFail("configured snapshot session did not stop cleanly")
                continue
            }
            XCTAssertEqual(releasedCount, configuration.maximumOwnedResources)
            XCTAssertEqual(runtime.state, .stopped)
            XCTAssertEqual(runtime.ownedResourceCount, 0)
            XCTAssertEqual(events.values, index == 0
                           ? ["+renderer", "-renderer", "+renderer", "-renderer"]
                           : ["+renderer", "-renderer"])
        }
    }

    func testNativeSessionConfigurationAcceptsExactBoundsAndRejectsInvalidValues() throws {
        let maximumStepClock = try XCTUnwrap(FixedStepClock.Configuration(
            stepIntervalSeconds: 0.001,
            maximumElapsedPerAdvance: 0.256,
            maximumStepsPerAdvance: EngineConfiguration.maximumStepsPerAdvance
        ))
        XCTAssertNotNil(EngineConfiguration(fixedStepClock: maximumStepClock, maximumOwnedResources: 1))
        XCTAssertNotNil(EngineConfiguration(maximumOwnedResources: EngineConfiguration.maximumResourceLimit))

        XCTAssertNil(EngineConfiguration(maximumOwnedResources: 0))
        XCTAssertNil(EngineConfiguration(maximumOwnedResources: EngineConfiguration.maximumResourceLimit + 1))
        let overLimitClock = try XCTUnwrap(FixedStepClock.Configuration(
            stepIntervalSeconds: 0.001,
            maximumElapsedPerAdvance: 0.257,
            maximumStepsPerAdvance: EngineConfiguration.maximumStepsPerAdvance + 1
        ))
        XCTAssertNil(EngineConfiguration(fixedStepClock: overLimitClock, maximumOwnedResources: 1))
        XCTAssertNil(FixedStepClock.Configuration(stepIntervalSeconds: 0,
                                                  maximumElapsedPerAdvance: 0.1,
                                                  maximumStepsPerAdvance: 1))
    }

    private func makeConfiguration(stepInterval: Double, maximumElapsed: Double,
                                   maximumSteps: Int, maximumResources: Int) throws -> EngineConfiguration {
        let clock = try XCTUnwrap(FixedStepClock.Configuration(
            stepIntervalSeconds: stepInterval,
            maximumElapsedPerAdvance: maximumElapsed,
            maximumStepsPerAdvance: maximumSteps
        ))
        return try XCTUnwrap(EngineConfiguration(fixedStepClock: clock,
                                                 maximumOwnedResources: maximumResources))
    }

    private func makeRuntime(graph: [EngineSubsystem]) throws -> EngineRuntime {
        let jobConfiguration = try XCTUnwrap(EngineJobSystemConfiguration(
            maximumConcurrentJobs: 1, maximumQueuedJobs: 2, activeProcessorCount: 1))
        return try EngineRuntime(configuration: .nativeLab, subsystems: graph,
                                 jobSystemConfiguration: jobConfiguration)
    }

    private final class EventLog: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [String] = []
        var values: [String] { lock.lock(); defer { lock.unlock() }; return storage }
        func append(_ value: String) { lock.lock(); defer { lock.unlock() }; storage.append(value) }
    }

    private actor JobGate {
        private var continuation: CheckedContinuation<Void, Never>?
        private var isReleased = false

        func pause() async {
            guard !isReleased else { return }
            await withCheckedContinuation { continuation in self.continuation = continuation }
        }

        func release() {
            isReleased = true
            continuation?.resume()
            continuation = nil
        }
    }
}
