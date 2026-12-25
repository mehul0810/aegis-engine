import Foundation
import XCTest
import simd
@testable import AegisCore

final class EngineRuntimeTests: XCTestCase {
    func testStreetStepObserverOnlySeesAcceptedMovement() {
        var simulation = StreetSimulation(layout: .testStreet)
        var control = simulation
        let input = Controls(throttle: 1, steer: 0.2)
        let dt = StreetSimulation.fixedStep
        var observed: [SceneSnapshot] = []
        for elapsed in [0, dt/2, dt/2, dt*2, 1] {
            simulation.advance(elapsed: elapsed, controls: input) { observed.append($0) }
        }
        let expected = (0..<9).map { _ in
            control.advance(elapsed: dt, controls: input)
            return control.snapshot
        }
        XCTAssertEqual(observed, expected)
        XCTAssertEqual(simulation.snapshot, control.snapshot)
    }

    private final class MarkerResource {}

    // Access stays on the test's lifecycle caller, including synchronous subsystem hooks.
    private final class StartupRegistration: @unchecked Sendable {
        enum Failure: Error, Equatable { case unavailable }

        weak var runtime: EngineRuntime?
        private(set) weak var resource: MarkerResource?
        private(set) var handles: [EngineResourceHandle<MarkerResource>] = []

        func register() throws {
            let runtime = try XCTUnwrap(self.runtime)
            let marker = MarkerResource()
            handles.append(try runtime.retainResource(marker))
            resource = marker
        }

        func startDependent() throws {
            if handles.count == 1 { throw Failure.unavailable }
        }
    }

    private final class LockedFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var storage = false
        var value: Bool { lock.lock(); defer { lock.unlock() }; return storage }
        func set() { lock.lock(); defer { lock.unlock() }; storage = true }
    }

    private actor CompletionGate {
        private var continuation: CheckedContinuation<Void, Never>?
        private var released = false

        func pause() async {
            guard !released else { return }
            await withCheckedContinuation { continuation in self.continuation = continuation }
        }

        func release() {
            released = true
            continuation?.resume()
            continuation = nil
        }
    }

    private func configuration(maximumOwnedResources: Int = 2,
                               stepIntervalSeconds: Double = 0.02,
                               maximumElapsedPerAdvance: Double = 0.10,
                               maximumStepsPerAdvance: Int = 5) throws -> EngineConfiguration {
        let clock = try XCTUnwrap(FixedStepClock.Configuration(
            stepIntervalSeconds: stepIntervalSeconds,
            maximumElapsedPerAdvance: maximumElapsedPerAdvance,
            maximumStepsPerAdvance: maximumStepsPerAdvance
        ))
        return try XCTUnwrap(EngineConfiguration(fixedStepClock: clock,
                                                 maximumOwnedResources: maximumOwnedResources))
    }

    func testNestedShutdownCannotReleaseResourcesDuringStopHooks() throws {
        // Only the synchronous lifecycle caller reads or writes this reference.
        final class Owner: @unchecked Sendable { weak var runtime: EngineRuntime? }
        let owner = Owner()
        let runtime = try EngineRuntime(configuration: configuration(), subsystems: [
            EngineSubsystem(identifier: "base", start: {}, stop: {
                XCTAssertEqual(owner.runtime?.ownedResourceCount, 1)
            }),
            EngineSubsystem(identifier: "dependent", dependencies: ["base"], start: {}, stop: {
                let nested = owner.runtime?.shutdown()
                XCTAssertEqual(nested?.completed, false)
                XCTAssertEqual(nested?.releasedResourceCount, 0)
                XCTAssertEqual(owner.runtime?.state, .stopping)
                XCTAssertEqual(owner.runtime?.ownedResourceCount, 1)
            })
        ])
        owner.runtime = runtime
        try runtime.start()
        let handle = try runtime.retainResource(MarkerResource())
        let report = runtime.shutdown()
        XCTAssertTrue(report.completed)
        XCTAssertEqual(report.releasedResourceCount, 1)
        XCTAssertNil(handle.resource)
        XCTAssertEqual(runtime.shutdown().releasedResourceCount, 0)
    }

    func testShutdownCancellationCanReadMetricsAndReenterStopAdmission() async throws {
        let jobs = try XCTUnwrap(EngineJobSystemConfiguration(
            maximumConcurrentJobs: 1, maximumQueuedJobs: 2, activeProcessorCount: 1))
        let runtime = try EngineRuntime(configuration: configuration(), subsystems: [],
                                        jobSystemConfiguration: jobs)
        try runtime.start()
        let gate = CompletionGate()
        let started = expectation(description: "job installed its cancellation handler")
        let handlerReturned = expectation(description: "handler safely reentered runtime")
        let shutdownReturned = expectation(description: "stop-admission returned")
        let reentered = LockedFlag()
        let handle = try runtime.submitJob(estimatedMemoryBytes: 1) {
            await withTaskCancellationHandler {
                started.fulfill()
                await gate.pause()
            } onCancel: {
                guard runtime.jobMetrics?.runningJobCount == 1 else { return }
                runtime.stopAdmission()
                reentered.set()
                handlerReturned.fulfill()
            }
        }
        await fulfillment(of: [started], timeout: 3)
        Task.detached {
            runtime.stopAdmission()
            shutdownReturned.fulfill()
        }
        await fulfillment(of: [handlerReturned, shutdownReturned], timeout: 3)
        await gate.release()
        guard reentered.value else { return }
        do {
            try await handle.value()
            XCTFail("Stopped job returned successfully")
        } catch is CancellationError {}
        let result = await runtime.shutdownAndDrain(timeout: 2)
        XCTAssertEqual(result, .drained)
        _ = runtime.shutdown()
        XCTAssertEqual(runtime.state, .stopped)
    }

    func testLifecycleAndClockAreBoundedAndCannotRestartAfterShutdown() throws {
        let runtime = EngineRuntime(configuration: try configuration())
        var clock = FixedStepClock(configuration: runtime.configuration.fixedStepClock)

        XCTAssertEqual(runtime.state, .created)
        XCTAssertThrowsError(try runtime.advance(clock: &clock, elapsedSeconds: 0.02)) {
            XCTAssertEqual($0 as? EngineRuntimeError,
                           .invalidState(operation: .advanceClock, currentState: .created))
        }

        try runtime.start()
        XCTAssertEqual(runtime.state, .running)
        XCTAssertThrowsError(try runtime.start()) {
            XCTAssertEqual($0 as? EngineRuntimeError, .invalidState(operation: .start, currentState: .running))
        }

        let first = try runtime.advance(clock: &clock, elapsedSeconds: 0.01)
        XCTAssertEqual(first.fixedSteps, 0)
        XCTAssertEqual(first.interpolationAlpha, 0.5, accuracy: 0.000_001)
        try runtime.resetClock(&clock)
        let afterReset = try runtime.advance(clock: &clock, elapsedSeconds: 0.01)
        XCTAssertEqual(afterReset.fixedSteps, 0)
        XCTAssertEqual(afterReset.interpolationAlpha, 0.5, accuracy: 0.000_001)

        let report = runtime.shutdown()
        XCTAssertTrue(report.completed)
        XCTAssertEqual(report.releasedResourceCount, 0)
        XCTAssertEqual(runtime.state, .stopped)
        XCTAssertEqual(runtime.shutdown().releasedResourceCount, 0)
        XCTAssertTrue(runtime.shutdown().completed)
        XCTAssertThrowsError(try runtime.advance(clock: &clock, elapsedSeconds: 0.02)) {
            XCTAssertEqual($0 as? EngineRuntimeError,
                           .invalidState(operation: .advanceClock, currentState: .stopped))
        }
        XCTAssertThrowsError(try runtime.start()) {
            XCTAssertEqual($0 as? EngineRuntimeError, .invalidState(operation: .start, currentState: .stopped))
        }
    }

    func testResourceCapacityHandlesAndShutdownReleaseOwnedReferences() throws {
        let runtime = EngineRuntime(configuration: try configuration(maximumOwnedResources: 1))
        try runtime.start()

        weak var weakMarker: MarkerResource?
        let handle: EngineResourceHandle<MarkerResource>
        do {
            let marker = MarkerResource()
            weakMarker = marker
            handle = try runtime.retainResource(marker)
        }
        XCTAssertNotNil(weakMarker)
        XCTAssertNotNil(handle.resource)
        XCTAssertEqual(runtime.ownedResourceCount, 1)
        XCTAssertThrowsError(try runtime.retainResource(MarkerResource())) {
            XCTAssertEqual($0 as? EngineRuntimeError, .ownedResourceLimitReached(limit: 1))
        }

        let report = runtime.shutdown()
        XCTAssertEqual(report.releasedResourceCount, 1)
        XCTAssertEqual(runtime.ownedResourceCount, 0)
        XCTAssertNil(handle.resource)
        XCTAssertNil(weakMarker)
        handle.release()
        XCTAssertNil(handle.resource)
    }

    @MainActor
    func testRollbackDisposalRejectsReentryAndPreservesJobAdmission() async throws {
        final class Probe {
            weak var runtime: EngineRuntime?
            init(_ runtime: EngineRuntime) { self.runtime = runtime }
            deinit {
                guard let runtime else { return XCTFail("Lost runtime during rollback") }
                XCTAssertEqual(runtime.state, .starting)
                XCTAssertFalse(runtime.shutdown().completed)
                XCTAssertThrowsError(try runtime.start())
                XCTAssertThrowsError(try runtime.retainResource(MarkerResource()))
                // A second executor must be able to observe the closed gate
                // without waiting for this destructor or closing the job pool.
                let done = DispatchSemaphore(value: 0)
                Task.detached {
                    let result = await runtime.shutdownAndDrain(timeout: 1)
                    XCTAssertEqual(result, .cancelled)
                    done.signal()
                }
                XCTAssertEqual(done.wait(timeout: .now() + 3), .success)
            }
        }
        final class Owner: @unchecked Sendable {
            weak var runtime: EngineRuntime?
            var handle: EngineResourceHandle<Probe>?
        }
        let owner = Owner()
        let jobs = try XCTUnwrap(EngineJobSystemConfiguration(
            maximumConcurrentJobs: 1, maximumQueuedJobs: 2, activeProcessorCount: 1))
        let runtime = try EngineRuntime(configuration: configuration(), subsystems: [
            EngineSubsystem(identifier: "display", start: {
                if owner.handle == nil, let runtime = owner.runtime {
                    owner.handle = try runtime.retainResource(Probe(runtime))
                    throw StartupRegistration.Failure.unavailable
                }
            }, stop: {})
        ], jobSystemConfiguration: jobs)
        owner.runtime = runtime
        XCTAssertThrowsError(try runtime.start()) {
            XCTAssertEqual(($0 as? EngineSubsystemStartFailure)?.receipt.rollbackOrder, ["display"])
        }
        XCTAssertEqual(runtime.state, .created)
        XCTAssertEqual(runtime.ownedResourceCount, 0)
        XCTAssertNil(try XCTUnwrap(owner.handle).resource)
        try runtime.start()
        let job = try runtime.submitJob(estimatedMemoryBytes: 1) { 42 }
        let value = try await job.value()
        XCTAssertEqual(value, 42)
        let result = await runtime.shutdownAndDrain(timeout: 2)
        XCTAssertEqual(result, .drained)
        XCTAssertTrue(runtime.shutdown().completed)
    }

    func testRetryAfterStartupRollbackIsolatesStaleResourceHandles() throws {
        let registration = StartupRegistration()
        let runtime = try EngineRuntime(configuration: configuration(maximumOwnedResources: 1), subsystems: [
            EngineSubsystem(identifier: "resource", start: { try registration.register() }, stop: {}),
            EngineSubsystem(identifier: "dependent", dependencies: ["resource"],
                            start: { try registration.startDependent() }, stop: {})
        ])
        registration.runtime = runtime

        XCTAssertThrowsError(try runtime.start()) { error in
            let failure = error as? EngineSubsystemStartFailure
            XCTAssertEqual(failure?.subsystemIdentifier, "dependent")
            XCTAssertEqual(failure?.underlyingError as? StartupRegistration.Failure, .unavailable)
            XCTAssertEqual(failure?.rolledBackSubsystems, ["dependent", "resource"])
        }
        let stale = try XCTUnwrap(registration.handles.first)
        let afterRollback = runtime.ownedResourceCount
        XCTAssertEqual(runtime.state, .created)
        XCTAssertEqual(afterRollback, 0)
        XCTAssertNil(stale.resource)
        XCTAssertNil(registration.resource, "Rollback must drop the registered object even if its handle survives.")

        try runtime.start()
        XCTAssertEqual(runtime.state, .running)
        XCTAssertEqual(registration.handles.count, 2)
        let current = try XCTUnwrap(registration.handles.last)
        XCTAssertNil(stale.resource, "A failed startup handle must not resolve the new registration.")
        stale.release()
        let afterStaleRelease = runtime.ownedResourceCount
        XCTAssertEqual(afterStaleRelease, 1)
        XCTAssertNotNil(current.resource)
        XCTAssertTrue(current.resource === registration.resource)
        XCTAssertThrowsError(try runtime.retainResource(MarkerResource())) {
            XCTAssertEqual($0 as? EngineRuntimeError, .ownedResourceLimitReached(limit: 1))
        }

        let shutdown = runtime.shutdown()
        XCTAssertTrue(shutdown.completed)
        XCTAssertEqual(shutdown.releasedResourceCount, 1)
        XCTAssertEqual(runtime.ownedResourceCount, 0)
        XCTAssertNil(current.resource)
        XCTAssertNil(registration.resource)
        let revision = ProcessInfo.processInfo.environment["GITHUB_SHA"] ?? "local"
        print("Runtime startup retry: fixture=startup-resource-retry-v1 revision=\(revision) "
              + "ownedAfterRollback=\(afterRollback) ownedAfterStaleRelease=\(afterStaleRelease) "
              + "releasedOnShutdown=\(shutdown.releasedResourceCount) finalOwned=\(runtime.ownedResourceCount)")
    }

    func testReleasingAHandleDropsItsResourceBeforeSessionShutdown() throws {
        let runtime = EngineRuntime(configuration: try configuration())
        try runtime.start()

        weak var weakMarker: MarkerResource?
        var handle: EngineResourceHandle<MarkerResource>?
        do {
            let marker = MarkerResource()
            weakMarker = marker
            handle = try runtime.retainResource(marker)
        }
        XCTAssertNotNil(weakMarker)

        handle?.release()

        XCTAssertNil(weakMarker)
        XCTAssertNil(handle?.resource)
        XCTAssertEqual(runtime.ownedResourceCount, 0)
        XCTAssertEqual(runtime.shutdown().releasedResourceCount, 0)
    }

    func testConfigurationRejectsUnboundedOrEmptyResourceRegistries() throws {
        XCTAssertNil(EngineConfiguration(maximumOwnedResources: 0))
        XCTAssertNil(EngineConfiguration(maximumOwnedResources: EngineConfiguration.maximumResourceLimit + 1))
        XCTAssertNotNil(try configuration(maximumOwnedResources: 1))
    }

    func testRuntimeConfigurationBoundsStepWorkWithoutChangingStandaloneClockAPI() throws {
        let highWorkClock = try XCTUnwrap(FixedStepClock.Configuration(
            stepIntervalSeconds: 0.000_001,
            maximumElapsedPerAdvance: 0.1,
            maximumStepsPerAdvance: Int.max
        ))
        XCTAssertNil(EngineConfiguration(fixedStepClock: highWorkClock, maximumOwnedResources: 1))

        let boundedClock = try XCTUnwrap(FixedStepClock.Configuration(
            stepIntervalSeconds: 0.000_001,
            maximumElapsedPerAdvance: 0.1,
            maximumStepsPerAdvance: EngineConfiguration.maximumStepsPerAdvance
        ))
        XCTAssertNotNil(EngineConfiguration(fixedStepClock: boundedClock, maximumOwnedResources: 1))
    }

    func testRuntimeRejectsAClockWithDifferentSessionConfiguration() throws {
        let runtime = EngineRuntime(configuration: try configuration())
        try runtime.start()
        var differentClock = FixedStepClock()

        XCTAssertThrowsError(try runtime.advance(clock: &differentClock, elapsedSeconds: 0.02)) {
            XCTAssertEqual($0 as? EngineRuntimeError, .clockConfigurationMismatch)
        }
    }

    func testNativeSimulationUsesSessionPolicyAndStopsWhenRuntimeStops() throws {
        let runtime = EngineRuntime(configuration: try configuration())
        try runtime.start()
        var simulation = try XCTUnwrap(StreetSimulation(runtime: runtime))
        let start = simulation.snapshot.player.position

        simulation.advance(elapsed: 0.01, controls: Controls(throttle: 1))
        XCTAssertEqual(simulation.snapshot.player.position, start)
        simulation.advance(elapsed: 0.01, controls: Controls(throttle: 1))
        XCTAssertNotEqual(simulation.snapshot.player.position, start)

        let positionAfterSteps = simulation.snapshot.player.position
        runtime.shutdown()
        simulation.advance(elapsed: 1, controls: Controls(throttle: 1))
        XCTAssertEqual(simulation.snapshot.player.position, positionAfterSteps)
    }

    func testSimulationCopiesAndNewRoutesKeepIndependentClockAccumulators() throws {
        let runtime = EngineRuntime(configuration: try configuration())
        try runtime.start()
        var original = try XCTUnwrap(StreetSimulation(runtime: runtime))
        let start = original.snapshot.player.position

        original.advance(elapsed: 0.01, controls: Controls(throttle: 1))
        var copy = original
        copy.advance(elapsed: 0.01, controls: Controls(throttle: 1))
        XCTAssertNotEqual(copy.snapshot.player.position, start)
        XCTAssertEqual(original.snapshot.player.position, start)

        original.advance(elapsed: 0.01, controls: Controls(throttle: 1))
        XCTAssertNotEqual(original.snapshot.player.position, start)

        original.advance(elapsed: 0.01, controls: Controls(throttle: 1))
        let originalBeforeRouteCreation = original.snapshot.player.position
        let secondRoute = try XCTUnwrap(StreetSimulation(runtime: runtime))
        let secondRouteStart = secondRoute.snapshot.player.position
        original.advance(elapsed: 0.01, controls: Controls(throttle: 1))
        XCTAssertNotEqual(original.snapshot.player.position, originalBeforeRouteCreation)
        XCTAssertEqual(secondRoute.snapshot.player.position, secondRouteStart)
    }

    func testConfiguredStepDurationPreservesMovementSpeed() throws {
        let sixtyHz = EngineRuntime(configuration: try configuration(
            stepIntervalSeconds: 1.0 / 60.0,
            maximumElapsedPerAdvance: 0.2,
            maximumStepsPerAdvance: 12
        ))
        let fiftyHz = EngineRuntime(configuration: try configuration(
            stepIntervalSeconds: 0.02,
            maximumElapsedPerAdvance: 0.2,
            maximumStepsPerAdvance: 10
        ))
        try sixtyHz.start()
        try fiftyHz.start()
        var fasterClock = try XCTUnwrap(StreetSimulation(runtime: sixtyHz))
        var slowerClock = try XCTUnwrap(StreetSimulation(runtime: fiftyHz))

        fasterClock.advance(elapsed: 0.2, controls: Controls(throttle: 1))
        slowerClock.advance(elapsed: 0.2, controls: Controls(throttle: 1))

        XCTAssertLessThan(simd_distance(fasterClock.snapshot.player.position,
                                        slowerClock.snapshot.player.position), 0.000_01)
    }

    func testStreetSimulationRejectsUnsupportedStepIntervals() throws {
        for interval in [0.000_5, 0.050_1, 1e40] {
            let runtime = EngineRuntime(configuration: try configuration(stepIntervalSeconds: interval))
            try runtime.start()
            XCTAssertNil(StreetSimulation(runtime: runtime), "Unexpected support for step \(interval) seconds")
            _ = runtime.shutdown()
        }
    }

    func testAStoppedSessionCanBeReplacedWithFreshRuntimeSessions() throws {
        for _ in 0..<3 {
            let runtime = EngineRuntime(configuration: try configuration())
            try runtime.start()
            XCTAssertNotNil(StreetSimulation(runtime: runtime))
            XCTAssertEqual(runtime.shutdown().releasedResourceCount, 0)
            XCTAssertNil(StreetSimulation(runtime: runtime))
        }
    }

    func testRuntimeDrainIncludesCompletionCallbacksAndRejectsLatePublication() async throws {
        let jobConfiguration = try XCTUnwrap(EngineJobSystemConfiguration(
            maximumConcurrentJobs: 1, maximumQueuedJobs: 1, activeProcessorCount: 1
        ))
        let runtime = EngineRuntime(configuration: .nativeLab,
                                     jobSystemConfiguration: jobConfiguration)
        try runtime.start()

        let callbackStarted = expectation(description: "completion callback started")
        let gate = CompletionGate()
        let published = LockedFlag()
        let job = try runtime.submitJob(estimatedMemoryBytes: 1, operation: { 42 }, onCompletion: { result in
            guard case .success = result else { return }
            callbackStarted.fulfill()
            await gate.pause()
            _ = runtime.withRunningSession { published.set() }
        })
        await fulfillment(of: [callbackStarted], timeout: 3)

        let timedOut = await runtime.shutdownAndDrain(timeout: 0.01)
        XCTAssertEqual(timedOut, .timedOut(runningJobCount: 1))
        XCTAssertFalse(published.value)
        let deferred = runtime.shutdown()
        XCTAssertFalse(deferred.completed)
        XCTAssertEqual(runtime.state, .stopping)

        await gate.release()
        let drained = await runtime.shutdownAndDrain(timeout: 2)
        XCTAssertEqual(drained, .drained)
        XCTAssertFalse(published.value)
        let completed = runtime.shutdown()
        XCTAssertTrue(completed.completed)
        XCTAssertEqual(completed.releasedResourceCount, 0)
        XCTAssertEqual(runtime.state, .stopped)
        let jobValue = try await job.value()
        XCTAssertEqual(jobValue, 42)
    }

}

extension EngineRuntimeTests {
    private func workerDecision(cpu: Double = 0.2, thermal: Bool = false) throws
        -> OptionalWorkOrchestrator.Coordinator.Decision {
        let limits = try XCTUnwrap(ResourceResidencyBudgetLimits(maximumDecodePeakEstimatedBytes: 100,
            maximumStagingEstimatedBytes: 100, maximumResidentEstimatedBytes: 100,
            maximumInFlightRetirementEstimatedBytes: 100, maximumTotalEstimatedBytes: 100,
            maximumTotalLogicalBytes: 100, maximumLiveLeaseCount: 8))
        let config = try XCTUnwrap(ResourcePressurePolicy.Configuration(budgetLimits: limits,
            engineEstimateThresholds: XCTUnwrap(.init(lowWaterBytes: 20, warningBytes: 60, criticalBytes: 80)),
            maximumOptionalAdmissionEstimatedBytes: 25, maximumResidencyReductionEstimatedBytes: 20,
            minimumRecoverySamples: 2, recoveryCooldownNanoseconds: 0, observesSystemPressure: false))
        var pressurePolicy = ResourcePressurePolicy(configuration: config)
        let normal = pressurePolicy.evaluate(.init(residency: ResourceResidencyBudget(limits: limits).snapshot,
            systemPressure: nil, monotonicTimeNanoseconds: 1))
        let policy = try XCTUnwrap(OptionalWorkOrchestrator(maximumPhysicsBodies: 4,
            maximumPhysicsChanges: 2, cpuWarningRatio: 0.8, cpuCriticalRatio: 1))
        var coordinator = OptionalWorkOrchestrator.Coordinator(policy: policy)
        return try XCTUnwrap(coordinator.evaluateDetailed(pressure: normal, cpuRatio: cpu,
            gpuRatio: 0.2, storageRatio: 0.2, thermalLimited: thermal, sampledAt: 2, now: 3,
            maximumAge: 4, activePhysics: 0, physicsBytes: 10, streamingBytes: 10,
            currentRank: 1, minimumRank: 0, preferredRank: 1, overlapBytes: 1, transitionCooldown: 2))
    }

    func testPhysicsSpareSlotsGateDispatchAndReturnAfterFailure() async throws {
        let decision = try workerDecision()
        XCTAssertFalse(decision.allowsPhysicsWorkers(atMonotonicTimeNanoseconds: 2))
        XCTAssertTrue(decision.allowsPhysicsWorkers(atMonotonicTimeNanoseconds: 5))
        XCTAssertFalse(decision.allowsPhysicsWorkers(atMonotonicTimeNanoseconds: 6))
        let jobs = try XCTUnwrap(EngineJobSystemConfiguration(maximumConcurrentJobs: 3,
            maximumQueuedJobs: 3, maximumOutstandingMemoryBytes: 8, activeProcessorCount: 3))
        let runtime = try EngineRuntime(configuration: configuration(), subsystems: [], jobSystemConfiguration: jobs)
        try runtime.start()
        let first = try runtime.submitPhysicsStep(decision: decision, maximumWorkers: Int.max,
                                                  estimatedMemoryBytes: 5, now: { 3 }) { slots in
            XCTAssertEqual(slots, 2)
            let load = try runtime.submitJob(estimatedMemoryBytes: 3) { 42 }
            XCTAssertEqual(runtime.jobMetrics?.runningJobCount, 1)
            XCTAssertEqual(runtime.jobMetrics?.queuedJobCount, 1)
            XCTAssertEqual(runtime.jobMetrics?.reservedMemoryBytes, 8)
            return load
        }
        let load = try await first.value()
        let payload = try await load.value()
        XCTAssertEqual(payload, 42)
        let failed: EngineJobHandle<Int> = try runtime.submitPhysicsStep(decision: decision,
            maximumWorkers: 1, estimatedMemoryBytes: 1, now: { 3 }) { slots in
            XCTAssertEqual(slots, 1)
            throw PhysicsFixtureError.denied
        }
        do {
            _ = try await failed.value()
            XCTFail("Expected refusal")
        } catch PhysicsFixtureError.denied {}
        for (sample, time, expected) in [(decision, UInt64(6), 0), (try workerDecision(cpu: 1), 3, 0),
                                         (try workerDecision(thermal: true), 3, 0), (decision, 3, 2)] {
            let tick = try runtime.submitPhysicsStep(decision: sample, maximumWorkers: 2,
                estimatedMemoryBytes: 1, now: { time }) { $0 }
            let grant = try await tick.value()
            XCTAssertEqual(grant, expected)
        }
        let drained = await runtime.shutdownAndDrain(timeout: 3)
        XCTAssertEqual(drained, .drained)
        XCTAssertTrue(runtime.shutdown().completed)
    }

    private enum PhysicsFixtureError: Error { case denied }

    func testPhysicsClockReadAfterQueueDelay() async throws {
        let jobs = try XCTUnwrap(EngineJobSystemConfiguration(maximumConcurrentJobs: 2,
            maximumQueuedJobs: 2, activeProcessorCount: 2))
        let runtime = EngineRuntime(configuration: .nativeLab, jobSystemConfiguration: jobs)
        try runtime.start()
        let gates = [CompletionGate(), CompletionGate()]
        let loaders = try gates.map { gate in try runtime.submitJob { await gate.pause() } }
        let expired = LockedFlag()
        let checked = LockedFlag()
        let tick = try runtime.submitPhysicsStep(decision: workerDecision(), maximumWorkers: 1,
            estimatedMemoryBytes: 1, now: {
                checked.set()
                return expired.value ? 6 : 3
            }) { $0 }
        XCTAssertEqual(runtime.jobMetrics?.queuedJobCount, 1)
        XCTAssertFalse(checked.value)
        expired.set()
        for gate in gates { await gate.release() }
        for loader in loaders { try await loader.value() }
        let grant = try await tick.value()
        XCTAssertTrue(checked.value)
        XCTAssertEqual(grant, 0)
        let drained = await runtime.shutdownAndDrain(timeout: 3)
        XCTAssertEqual(drained, .drained)
        XCTAssertTrue(runtime.shutdown().completed)
    }

    func testPhysicsClosedSchedulerCannotStartSerialTick() throws {
        let jobs = try XCTUnwrap(EngineJobSystemConfiguration(maximumConcurrentJobs: 2,
            maximumQueuedJobs: 1, activeProcessorCount: 2))
        let closed = EngineJobSystem(configuration: jobs)
        closed.stopAdmission()
        // Simulate admission after stop won the lock but before task cancellation.
        for maximum in [0, 1] {
            XCTAssertThrowsError(try closed.withPhysicsSlots(maximum: maximum) { _ in
                XCTFail("A closed scheduler executed a tick")
            }) { XCTAssertTrue($0 is CancellationError) }
        }
    }

    func testPhysicsCommitSurvivesStopAdmissionAndDrains() async throws {
        let jobs = try XCTUnwrap(EngineJobSystemConfiguration(maximumConcurrentJobs: 2,
            maximumQueuedJobs: 1, activeProcessorCount: 2))
        let runtime = try EngineRuntime(configuration: configuration(), subsystems: [], jobSystemConfiguration: jobs)
        try runtime.start()
        let tick = try runtime.submitPhysicsStep(decision: workerDecision(), maximumWorkers: 1,
            estimatedMemoryBytes: 1, now: { 3 }) { grant in
            runtime.stopAdmission()
            XCTAssertFalse(runtime.shutdown().completed)
            return grant
        }
        let committed = try await tick.value()
        XCTAssertEqual(committed, 1)
        let drained = await runtime.shutdownAndDrain(timeout: 3)
        XCTAssertEqual(drained, .drained)
        XCTAssertTrue(runtime.shutdown().completed)
        XCTAssertEqual(runtime.jobMetrics?.reservedMemoryBytes, 0)
    }

    func testStructuredRuntimeFaultClosesAdmissionAndKeepsFirstReason() throws {
        let runtime = EngineRuntime(configuration: try configuration())
        let reason = EngineRuntimeFault(domain: .storage, cause: .unavailable)
        XCTAssertNil(runtime.containFault(reason))
        XCTAssertEqual(runtime.state, .created)
        try runtime.start()
        let owner = try runtime.retainResource(MarkerResource())
        let receipt = try XCTUnwrap(runtime.containFault(reason))
        XCTAssertEqual(receipt.firstFault, reason)
        XCTAssertEqual(receipt.stateAtFirstFault, .running)
        XCTAssertEqual(receipt.state, .stopping)
        XCTAssertEqual(receipt.registeredResourcesAtFirstFault, 1)
        XCTAssertEqual(receipt.registeredResources, 1)
        XCTAssertEqual(receipt.drainOutcome, .notObserved)
        XCTAssertNotNil(owner.resource)
        XCTAssertThrowsError(try runtime.retainResource(MarkerResource()))
        var clock = FixedStepClock(configuration: runtime.configuration.fixedStepClock)
        XCTAssertThrowsError(try runtime.advance(clock: &clock, elapsedSeconds: 0.02))
        XCTAssertThrowsError(try runtime.submitJob(estimatedMemoryBytes: 1) { 1 })
        XCTAssertEqual(runtime.containFault(.init(domain: .memory, cause: .capacityRefused)), receipt)
        let shutdown = runtime.shutdown()
        XCTAssertTrue(shutdown.completed)
        XCTAssertEqual(shutdown.releasedResourceCount, 1)
        let terminal = try XCTUnwrap(runtime.faultReceipt)
        XCTAssertEqual(terminal.state, .stopped)
        XCTAssertEqual(terminal.registeredResources, 0)
        XCTAssertEqual(terminal.drainOutcome, .drained)
        XCTAssertNil(owner.resource)
        XCTAssertEqual(runtime.containFault(.init(domain: .host, cause: .timeout)), terminal)
        let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(terminal)) as? [String: Any])
        XCTAssertEqual(encoded["schemaVersion"] as? Int, 1)
        XCTAssertEqual((encoded["firstFault"] as? [String: String])?["domain"], "storage")
        XCTAssertThrowsError(try runtime.start())
        let replacement = EngineRuntime(configuration: try configuration())
        try replacement.start()
        XCTAssertNil(replacement.faultReceipt)
        XCTAssertTrue(replacement.shutdown().completed)
    }

    func testFaultDrainTimeoutDoesNotReleaseOwnersOrPermitLatePublication() async throws {
        let jobs = try XCTUnwrap(EngineJobSystemConfiguration(maximumConcurrentJobs: 1,
            maximumQueuedJobs: 1, activeProcessorCount: 1))
        let runtime = EngineRuntime(configuration: .nativeLab, jobSystemConfiguration: jobs)
        try runtime.start()
        let owner = try runtime.retainResource(MarkerResource())
        let started = expectation(description: "Completion entered the existing retirement boundary")
        let gate = CompletionGate()
        let published = LockedFlag()
        let work = try runtime.submitJob(estimatedMemoryBytes: 1, operation: { 42 }, onCompletion: { _ in
            started.fulfill()
            await gate.pause()
            _ = runtime.withRunningSession { published.set() }
        })
        await fulfillment(of: [started], timeout: 3)
        let reason = EngineRuntimeFault(domain: .rendering, cause: .commandFailed)
        XCTAssertEqual(runtime.containFault(reason)?.state, .stopping)
        let timeout = await runtime.shutdownAndDrain(timeout: 0.01)
        XCTAssertEqual(timeout, .timedOut(runningJobCount: 1))
        let stalled = try XCTUnwrap(runtime.faultReceipt)
        XCTAssertEqual(stalled.drainOutcome, .timedOut)
        XCTAssertEqual(stalled.drainDetailCount, 1)
        XCTAssertEqual(stalled.registeredResources, 1)
        XCTAssertFalse(runtime.shutdown().completed)
        // Resume the blocked completion even if an assertion fails.
        await gate.release()
        let drained = await runtime.shutdownAndDrain(timeout: 2)
        XCTAssertEqual(drained, .drained)
        XCTAssertEqual(runtime.faultReceipt?.drainOutcome, .drained)
        XCTAssertNil(runtime.faultReceipt?.drainDetailCount)
        XCTAssertEqual(runtime.faultReceipt?.registeredResources, 1)
        XCTAssertNotNil(owner.resource)
        XCTAssertFalse(published.value)
        XCTAssertEqual(runtime.shutdown().releasedResourceCount, 1)
        XCTAssertEqual(runtime.faultReceipt?.state, .stopped)
        XCTAssertEqual(runtime.faultReceipt?.registeredResources, 0)
        XCTAssertNil(owner.resource)
        _ = try await work.value()
    }

}
