import AegisCore
import XCTest

final class WorldSectorStreamTests: XCTestCase, @unchecked Sendable {
    private typealias Stream = WorldSectorStream<Int, Int>
    private enum FixtureError: Error { case unavailable }

    private final class ExpectationSignal: @unchecked Sendable {
        private let expectation: XCTestExpectation

        init(_ expectation: XCTestExpectation) { self.expectation = expectation }
        func fulfill() { expectation.fulfill() }
    }

    private final class ShutdownOnDeinitPayload: @unchecked Sendable {
        private let runtime: EngineRuntime
        private let signal: ExpectationSignal

        init(runtime: EngineRuntime, signal: ExpectationSignal) {
            self.runtime = runtime
            self.signal = signal
        }

        deinit {
            runtime.stopAdmission()
            signal.fulfill()
        }
    }

    private actor Loader {
        private var calls: [Int] = []
        private var gate: CheckedContinuation<Void, Never>?
        private var released = false
        private(set) var observedCancellation = false

        func load(_ id: Int, start: XCTestExpectation? = nil) async throws -> Int {
            calls.append(id)
            let attempt = calls.filter { $0 == id }.count
            if let start, attempt == 1 {
                start.fulfill()
                if !released { await withCheckedContinuation { gate = $0 } }
                observedCancellation = Task.isCancelled
            } else if id == 2 && attempt == 1 {
                throw FixtureError.unavailable
            }
            return id * 100 + attempt
        }

        func release() {
            released = true
            gate?.resume()
            gate = nil
        }

        func attempts(_ id: Int) -> Int { calls.filter { $0 == id }.count }
    }

    private actor ChurnLoader {
        private let starts: [ExpectationSignal]
        private var calls = 0
        private var gates: [Int: CheckedContinuation<Void, Never>] = [:]
        private var cancellations: [Int: Bool] = [:]

        init(starts: [ExpectationSignal]) { self.starts = starts }

        func load(_ id: Int) async -> Int {
            calls += 1
            let attempt = calls
            await withCheckedContinuation { continuation in
                gates[attempt] = continuation
                starts[attempt - 1].fulfill()
            }
            cancellations[attempt] = Task.isCancelled
            return id * 100 + attempt
        }

        func release(_ attempt: Int) {
            gates.removeValue(forKey: attempt)?.resume()
        }

        func attemptCount() -> Int { calls }
        func wasCancelled(_ attempt: Int) -> Bool? { cancellations[attempt] }
    }

    private actor QueueErrorLoader {
        private var calls: [Int] = []
        func load(_ id: Int) throws -> Int {
            calls.append(id)
            if id == 2 && calls.filter({ $0 == id }).count == 1 {
                // The same error from a loader is a genuine load failure, not a submit rejection.
                throw EngineJobSystemError.queueFull(limit: 42)
            }
            return id
        }
        func recordedCalls() -> [Int] { calls }
    }

    private func request(_ id: Int) throws -> Stream.Request {
        let origin = try XCTUnwrap(WorldPosition(meters: [1e12 + Double(id) * 100, 0, 0]))
        return .init(id: id, origin: origin, residentBytes: 100)
    }

    private func budget(total: Int = 100, resident: Int = 100) throws -> ResourceResidencyBudget {
        ResourceResidencyBudget(limits: try XCTUnwrap(ResourceResidencyBudgetLimits(
            maximumDecodePeakEstimatedBytes: 0, maximumStagingEstimatedBytes: total,
            maximumResidentEstimatedBytes: resident, maximumInFlightRetirementEstimatedBytes: 0,
            maximumTotalEstimatedBytes: total, maximumTotalLogicalBytes: total, maximumLiveLeaseCount: 3)))
    }

    private func pressurePolicy(_ shared: ResourceResidencyBudget) throws -> ResourcePressurePolicy {
        ResourcePressurePolicy(configuration: try XCTUnwrap(.init(
            budgetLimits: shared.limits,
            engineEstimateThresholds: try XCTUnwrap(.init(lowWaterBytes: 200, warningBytes: 350, criticalBytes: 400)),
            maximumOptionalAdmissionEstimatedBytes: 100, maximumResidencyReductionEstimatedBytes: 100,
            minimumRecoverySamples: 2, recoveryCooldownNanoseconds: 10)))
    }

    func testPressureTrimsLowestPriorityGenerationAndWaitsForRecovery() async throws {
        let shared = try budget(total: 400, resident: 400)
        var policy = try pressurePolicy(shared)
        func sample(_ time: UInt64, _ level: ResourcePressurePolicy.SystemPressure?) -> ResourcePressurePolicy.Decision {
            policy.evaluate(.init(residency: shared.snapshot, systemPressure: level, monotonicTimeNanoseconds: time))
        }
        let stream = try XCTUnwrap(Stream(maximumSectors: 3, maximumSectorBytes: 100,
                                          maximumResidentBytes: 300, maximumConcurrentLoads: 1,
                                          residencyBudget: shared) { Int($0.generationID) })
        let visible = try request(1)
        let next = Stream.Request(id: visible.id, origin: visible.origin, residentBytes: 100, generationID: 1)
        let near = try request(3)
        let optional = [near, next]
        let first = try await stream.update(required: [visible], optional: optional, pressure: sample(0, .normal))
        XCTAssertEqual(first, [visible, near])
        await stream.waitForLoads()
        let missing = try await stream.update(required: [visible], optional: optional, pressure: sample(1, nil))
        XCTAssertEqual(missing, first)
        let recovering = try await stream.update(required: [visible], optional: optional, pressure: sample(2, .normal))
        XCTAssertEqual(recovering, first)
        try await stream.update(required: [visible], optional: optional, pressure: sample(11, .normal))
        await stream.waitForLoads()
        XCTAssertEqual(shared.snapshot.resident.estimatedByteCount, 300)
        let trimmed = try await stream.update(required: [visible], optional: optional, pressure: sample(12, .warning))
        XCTAssertEqual(trimmed, [visible, near])
        XCTAssertEqual(shared.snapshot.resident.estimatedByteCount, 200)
        let old = await stream.payload(for: visible)
        let dropped = await stream.payload(for: next)
        XCTAssertEqual(old, 0)
        XCTAssertNil(dropped)
        let pending = try await stream.update(required: [visible], optional: optional, pressure: sample(18, .normal))
        XCTAssertEqual(pending, trimmed)
        let recovered = try await stream.update(required: [visible], optional: optional, pressure: sample(22, .normal))
        XCTAssertEqual(recovered, [visible, near, next])
        await stream.waitForLoads()
        let replacement = await stream.payload(for: next)
        XCTAssertEqual(replacement, 1)
        try await stream.update([])
        XCTAssertEqual(shared.snapshot.liveLeaseCount, 0)
    }

    func testRequiredHandoffValidatesBeforePublishingOnRuntimeStream() async throws {
        let shared = try budget(total: 200, resident: 200)
        let runtime = EngineRuntime(configuration: .nativeLab, jobSystemConfiguration: try XCTUnwrap(.init(
            maximumConcurrentJobs: 1, maximumQueuedJobs: 2, activeProcessorCount: 1)))
        try runtime.start()
        let stream = try XCTUnwrap(Stream(maximumSectors: 2, maximumSectorBytes: 100,
            maximumResidentBytes: 200, maximumConcurrentLoads: 1, runtime: runtime,
            residencyBudget: shared) { $0.id })
        let original = try request(1)
        try await stream.update([original])
        await stream.waitForLoads()
        do {
            _ = try await stream.updateRequired([original, original, original])
            XCTFail("oversized window was accepted")
        } catch WorldSectorWindow<Int, Int>.Rejection.tooManySectors {}
        let changed = Stream.Request(id: original.id, origin: original.origin, residentBytes: 99)
        do {
            _ = try await stream.updateRequired([changed])
            XCTFail("changed resident cost was accepted")
        } catch WorldSectorWindow<Int, Int>.Rejection.changedResidentSector {}
        let preserved = try await stream.updateRequired([original])
        XCTAssertEqual(preserved, [.resident])
        XCTAssertEqual(shared.snapshot.currentLogicalByteCount, 100)
        try await stream.update([])
        runtime.stopAdmission()
        do {
            _ = try await stream.updateRequired([original])
            XCTFail("closed runtime accepted a required window")
        } catch WorldSectorStreamError.stopped {}
        let drained = await runtime.shutdownAndDrain(timeout: 2)
        XCTAssertEqual(drained, .drained)
        _ = runtime.shutdown()
        XCTAssertEqual(shared.snapshot.liveLeaseCount, 0)
    }

    func testRequiredHandoffJoinsInFlightAndRetriesOnlyTheExactFailure() async throws {
        let shared = try budget(total: 300, resident: 300)
        let loader = Loader()
        let started = expectation(description: "original generation in flight")
        let stream = try XCTUnwrap(Stream(maximumSectors: 3, maximumSectorBytes: 100,
            maximumResidentBytes: 300, maximumConcurrentLoads: 1, residencyBudget: shared) { request in
                let result = try await loader.load(request.id, start: request.id == 1 ? started : nil)
                if request.id == 3 { throw FixtureError.unavailable }
                return result
            })
        let first = try request(1), second = try request(2), third = try request(3)
        let all = [first, second, third]
        let cold = try await stream.updateRequired(all)
        XCTAssertEqual(cold, [.absent, .absent, .absent])
        await fulfillment(of: [started], timeout: 2)
        let pending = try await stream.updateRequired(all)
        XCTAssertEqual(pending, [.loading, .waiting, .waiting])
        await loader.release()
        await stream.waitForLoads()
        let moved = Stream.Request(id: second.id, origin: first.origin, residentBytes: second.residentBytes)
        let failures = try await stream.updateRequired(all, retryingFailureOf: moved)
        XCTAssertEqual(failures, [.resident, .failed, .failed])
        do {
            _ = try await stream.updateRequired([second, second], retryingFailureOf: second)
            XCTFail("invalid handoff was accepted")
        } catch WorldSectorWindow<Int, Int>.Rejection.duplicateSector {}
        let retry = try await stream.updateRequired([second, third, first], retryingFailureOf: second)
        XCTAssertEqual(retry, [.failed, .failed, .resident])
        await stream.waitForLoads()
        let settled = try await stream.updateRequired(all)
        XCTAssertEqual(settled, [.resident, .resident, .failed])
        let a = await loader.attempts(1), b = await loader.attempts(2), c = await loader.attempts(3)
        XCTAssertEqual([a, b, c], [1, 2, 1])
        let replacement = Stream.Request(id: first.id, origin: first.origin, residentBytes: 100, generationID: 1)
        let overlap = try await stream.updateRequired([first, replacement])
        XCTAssertEqual(overlap, [.resident, .absent])
        await stream.waitForLoads()
        try await stream.update([])
        XCTAssertEqual(shared.snapshot.liveLeaseCount, 0)
    }

    func testMeasuredGrantAtActorAdmissionPreservesRequiredAndReleasesPrefetch() async throws {
        let shared = try budget(total: 400, resident: 400)
        var memory = try pressurePolicy(shared)
        let stream = try XCTUnwrap(Stream(maximumSectors: 3, maximumSectorBytes: 100,
            maximumResidentBytes: 300, maximumConcurrentLoads: 1, residencyBudget: shared) { $0.id })
        let required = try request(1)
        let optional = try request(2)
        var coordinator = OptionalWorkOrchestrator.Coordinator(policy: try XCTUnwrap(
            .init(maximumPhysicsBodies: 1, maximumPhysicsChanges: 1, cpuWarningRatio: 0.8, cpuCriticalRatio: 1)))
        let budgets = try XCTUnwrap(OptionalWorkOrchestrator.Coordinator.TimingBudgets(cpu: 5, gpu: 5, storage: 5))
        func grant(_ start: UInt64, load: UInt64 = 1) throws -> OptionalWorkOrchestrator.Coordinator.Decision {
            let pressure = memory.evaluate(.init(residency: shared.snapshot, systemPressure: .normal,
                                                 monotonicTimeNanoseconds: start + 1))
            return try XCTUnwrap(coordinator.evaluateMeasured(pressure: pressure, budgets: budgets,
                cpuNanoseconds: 1, gpuNanoseconds: 1, storageNanoseconds: load, thermalLimited: false,
                startedAt: start, now: start + 5, maximumAge: 10, activePhysics: 0, physicsBytes: 0,
                streamingBytes: 100, currentRank: 0, minimumRank: 0, preferredRank: 0,
                overlapBytes: 100, transitionCooldown: 0))
        }
        let loader = Loader()
        let started = expectation(description: "required load occupies the only slot")
        let blocked = try XCTUnwrap(Stream(maximumSectors: 2, maximumSectorBytes: 100,
            maximumResidentBytes: 200, maximumConcurrentLoads: 1, residencyBudget: shared) { request in
                try await loader.load(request.id, start: request.id == 1 ? started : nil)
            })
        let later = try request(3)
        let selected = try await blocked.update(required: [required], optional: [later],
            decision: grant(1), now: { 6 })
        XCTAssertEqual(selected, [required, later])
        await fulfillment(of: [started], timeout: 2)
        await loader.release()
        await blocked.waitForLoads()
        let attempts = await loader.attempts(later.id)
        let usage = await blocked.usage
        XCTAssertEqual(attempts, 0)
        XCTAssertEqual(usage.deferredCount, 1)
        XCTAssertEqual(shared.snapshot.liveLeaseCount, 1)
        try await blocked.update(required: [required], optional: [later], decision: grant(12), now: { 17 })
        await blocked.waitForLoads()
        let recovered = await blocked.payload(for: later)
        XCTAssertEqual(recovered, 301)
        try await blocked.update([])
        XCTAssertEqual(shared.snapshot.liveLeaseCount, 0)

        // Memory is still fresh at +11. The older work window has already expired.
        for (start, offset, load): (UInt64, UInt64, UInt64) in [(20, 4, 1), (30, 11, 1), (50, 6, 4)] {
            let selected = try await stream.update(required: [required], optional: [optional],
                decision: grant(start, load: load), now: { start + offset })
            XCTAssertEqual(selected, [required])
            await stream.waitForLoads()
            let value = await stream.payload(for: required)
            XCTAssertEqual(value, required.id)
            XCTAssertEqual(shared.snapshot.liveLeaseCount, 1)
        }
        final class ExpiringClock: @unchecked Sendable {
            private let lock = NSLock()
            private var first = true

            func read() -> UInt64 {
                lock.withLock {
                    defer { first = false }
                    return first ? 65 : 71
                }
            }
        }
        let clock = ExpiringClock()
        let expired = try await stream.update(required: [required], optional: [optional],
            decision: grant(60), now: { clock.read() })
        XCTAssertEqual(expired, [required, optional])
        let deferred = await stream.usage
        XCTAssertEqual(deferred.deferredCount, 1)
        XCTAssertEqual(shared.snapshot.liveLeaseCount, 1)
        let accepted = try await stream.update(required: [required], optional: [optional],
            decision: grant(75), now: { 85 })
        XCTAssertEqual(accepted, [required, optional])
        await stream.waitForLoads()
        let prefetched = await stream.payload(for: optional)
        XCTAssertEqual(prefetched, optional.id)
        XCTAssertEqual(shared.snapshot.liveLeaseCount, 2)
        try await stream.update([required, optional])
        XCTAssertEqual(shared.snapshot.liveLeaseCount, 2)
        try await stream.update([])
        XCTAssertEqual(shared.snapshot.liveLeaseCount, 0)
        // A second one-slot window requires the deferred tile directly.
        try await blocked.update(required: [required], optional: [later], decision: grant(90), now: { 95 })
        await blocked.waitForLoads()
        let promoted = try await blocked.updateRequired([required, later])
        XCTAssertEqual(promoted, [.resident, .deferred])
        await blocked.waitForLoads()
        let joined = await blocked.payload(for: later)
        XCTAssertEqual(joined, 302)
        try await blocked.update([])
        XCTAssertEqual(shared.snapshot.liveLeaseCount, 0)
    }

    func testTimedPressureAdmissionExpiresAndRecoversWithoutEvictingRequiredSectors() async throws {
        let shared = try budget(total: 400, resident: 400)
        var policy = try pressurePolicy(shared)
        let stream = try XCTUnwrap(Stream(maximumSectors: 3, maximumSectorBytes: 100,
                                          maximumResidentBytes: 300, maximumConcurrentLoads: 1,
                                          residencyBudget: shared) { $0.id })
        let required = try request(1)
        let optional = try request(3)
        let normal = policy.evaluate(.init(residency: shared.snapshot, systemPressure: .normal,
                                           monotonicTimeNanoseconds: 10))
        let future = try await stream.update(required: [required], optional: [optional], pressure: normal,
                                             atMonotonicTimeNanoseconds: 9, maximumSampleAgeNanoseconds: 5)
        XCTAssertEqual(future, [required])
        await stream.waitForLoads()
        let expired = try await stream.update(required: [required], optional: [optional], pressure: normal,
                                              atMonotonicTimeNanoseconds: 16, maximumSampleAgeNanoseconds: 5)
        XCTAssertEqual(expired, [required])
        let fresh = policy.evaluate(.init(residency: shared.snapshot, systemPressure: .normal,
                                          monotonicTimeNanoseconds: 20))
        let accepted = try await stream.update(required: [required], optional: [optional], pressure: fresh,
                                               atMonotonicTimeNanoseconds: 25, maximumSampleAgeNanoseconds: 5)
        XCTAssertEqual(accepted, [required, optional])
        await stream.waitForLoads()
        XCTAssertEqual(shared.snapshot.resident.estimatedByteCount, 200)
        let warning = policy.evaluate(.init(residency: shared.snapshot, systemPressure: .warning,
                                            monotonicTimeNanoseconds: 30))
        let reduced = try await stream.update(required: [required], optional: [optional], pressure: warning,
                                              atMonotonicTimeNanoseconds: 36, maximumSampleAgeNanoseconds: 5)
        XCTAssertEqual(reduced, [required])
        XCTAssertEqual(shared.snapshot.resident.estimatedByteCount, 100)
        let payload = await stream.payload(for: required)
        XCTAssertEqual(payload, required.id)
        try await stream.update([])
        XCTAssertEqual(shared.snapshot.liveLeaseCount, 0)
    }

    func testPressureSkipsOversizedGenerationsInBothDirectionsOnRuntimeStream() async throws {
        let shared = try budget(total: 400, resident: 400)
        var policy = try pressurePolicy(shared)
        let runtime = EngineRuntime(configuration: .nativeLab, jobSystemConfiguration: try XCTUnwrap(.init(
            maximumConcurrentJobs: 1, maximumQueuedJobs: 3, activeProcessorCount: 1)))
        try runtime.start()
        let stream = try XCTUnwrap(Stream(maximumSectors: 3, maximumSectorBytes: 150,
                                          maximumResidentBytes: 300, maximumConcurrentLoads: 1,
                                          runtime: runtime, residencyBudget: shared) { $0.id })
        let small = try request(1)
        let large = Stream.Request(id: 3, origin: small.origin, residentBytes: 150)
        let extra = Stream.Request(id: 4, origin: small.origin, residentBytes: 50)
        let normal = policy.evaluate(.init(residency: shared.snapshot, systemPressure: .normal,
                                           monotonicTimeNanoseconds: 0))
        let selected = try await stream.update(required: [], optional: [large, small, extra], pressure: normal)
        XCTAssertEqual(selected, [small])
        await stream.waitForLoads()
        try await stream.update([small, large])
        await stream.waitForLoads()
        XCTAssertEqual(shared.snapshot.currentLogicalByteCount, 250)
        let warning = policy.evaluate(.init(residency: shared.snapshot, systemPressure: .warning,
                                            monotonicTimeNanoseconds: 1))
        let kept = try await stream.update(required: [], optional: [small, large], pressure: warning)
        XCTAssertEqual(kept, [large])
        XCTAssertEqual(shared.snapshot.currentLogicalByteCount, 150)
        try await stream.update([])
        let drained = await runtime.shutdownAndDrain(timeout: 2)
        XCTAssertEqual(drained, .drained)
        _ = runtime.shutdown()
        XCTAssertEqual(shared.snapshot.liveLeaseCount, 0)
    }

    func testPressureValidatesDeferredRequestsBeforeEviction() async throws {
        let shared = try budget(total: 400, resident: 400)
        var policy = try pressurePolicy(shared)
        let stream = try XCTUnwrap(Stream(maximumSectors: 2, maximumSectorBytes: 150,
                                          maximumResidentBytes: 200, maximumConcurrentLoads: 1,
                                          residencyBudget: shared) { $0.id })
        let first = try request(1)
        let large = Stream.Request(id: 3, origin: first.origin, residentBytes: 150)
        try await stream.update([large])
        await stream.waitForLoads()
        let pressure = policy.evaluate(.init(residency: shared.snapshot, systemPressure: .critical,
                                             monotonicTimeNanoseconds: 0))
        typealias Rejection = WorldSectorWindow<Int, Int>.Rejection
        let invalid: [([Stream.Request], Rejection)] = [
            ([first, first], .duplicateSector), ([first, large], .windowBudgetExceeded),
            ([first, first, first], .tooManySectors),
            ([.init(id: 2, origin: first.origin, residentBytes: -1)], .invalidSectorCost),
            ([.init(id: 3, origin: first.origin, residentBytes: 50)], .changedResidentSector)
        ]
        for (requests, expected) in invalid {
            do {
                try await stream.update(required: [], optional: requests, pressure: pressure)
                XCTFail("Accepted invalid optional requests")
            } catch let error as Rejection { XCTAssertEqual(error, expected) }
            XCTAssertEqual(shared.snapshot.currentLogicalByteCount, 150)
        }
        let kept = try await stream.update(required: [], optional: [large], pressure: pressure)
        XCTAssertEqual(kept, [large], "A whole sector cannot fit the reduction ceiling")
        let required = try await stream.update(required: [first], optional: [], pressure: pressure)
        XCTAssertEqual(required, [first])
        await stream.waitForLoads()
        let payload = await stream.payload(for: first)
        XCTAssertEqual(payload, 1)
    }

    func testPressureCancelsOptionalLoadWithoutReusingItsStagingCharge() async throws {
        let shared = try budget(total: 400, resident: 400)
        var policy = try pressurePolicy(shared)
        let started = expectation(description: "Optional loader began")
        let loader = Loader()
        let stream = try XCTUnwrap(Stream(maximumSectors: 2, maximumSectorBytes: 100,
                                          maximumResidentBytes: 200, maximumConcurrentLoads: 1,
                                          residencyBudget: shared) { try await loader.load($0.id, start: started) })
        let request = try request(1)
        let normal = policy.evaluate(.init(residency: shared.snapshot, systemPressure: .normal,
                                           monotonicTimeNanoseconds: 0))
        try await stream.update(required: [], optional: [request], pressure: normal)
        await fulfillment(of: [started], timeout: 3)
        let missing = policy.evaluate(.init(residency: shared.snapshot, systemPressure: nil,
                                            monotonicTimeNanoseconds: 1))
        let kept = try await stream.update(required: [], optional: [request], pressure: missing)
        XCTAssertEqual(kept, [request])
        let critical = policy.evaluate(.init(residency: shared.snapshot, systemPressure: .critical,
                                             monotonicTimeNanoseconds: 2))
        let target = try await stream.update(required: [], optional: [request], pressure: critical)
        XCTAssertTrue(target.isEmpty)
        XCTAssertEqual(shared.snapshot.staging.estimatedByteCount, 100)
        await loader.release()
        await stream.waitForLoads()
        let cancelled = await loader.observedCancellation
        XCTAssertTrue(cancelled)
        XCTAssertEqual(shared.snapshot.liveLeaseCount, 0)
        XCTAssertEqual(shared.snapshot.resident.peakEstimatedByteCount, 0)
    }

    func testSharedBudgetBlocksSecondStreamBeforeLoadAndRecoversAfterEviction() async throws {
        let shared = try budget()
        let loader = Loader()
        func stream() throws -> Stream {
            try XCTUnwrap(Stream(maximumSectors: 1, maximumSectorBytes: 100,
                                 maximumResidentBytes: 100, maximumConcurrentLoads: 1,
                                 residencyBudget: shared) { try await loader.load($0.id) })
        }
        let first = try stream()
        let second = try stream()
        try await first.update([request(1)])
        await first.waitForLoads()
        XCTAssertEqual(shared.snapshot.resident.estimatedByteCount, 100)
        try await second.update([request(3)])
        await second.waitForLoads()
        let rejected = await second.loadError(for: 3)
        XCTAssertEqual(rejected as? ResourceResidencyBudgetError,
                       .totalEstimatedBudgetExceeded(requiredEstimatedByteCount: 200, limit: 100))
        let attempts = await loader.attempts(3)
        XCTAssertEqual(attempts, 0)
        XCTAssertEqual(shared.snapshot.liveLeaseCount, 1)

        var policy = ResourcePressurePolicy(configuration: try XCTUnwrap(.init(
            budgetLimits: shared.limits,
            engineEstimateThresholds: try XCTUnwrap(.init(lowWaterBytes: 10, warningBytes: 80, criticalBytes: 100)),
            maximumOptionalAdmissionEstimatedBytes: 100, maximumResidencyReductionEstimatedBytes: 100,
            minimumRecoverySamples: 2, recoveryCooldownNanoseconds: 10)))
        func observe(_ time: UInt64) -> ResourcePressurePolicy.Decision {
            policy.evaluate(.init(residency: shared.snapshot, systemPressure: .normal,
                                  monotonicTimeNanoseconds: time))
        }
        XCTAssertEqual(observe(0).priority, .critical)
        try await first.update([])
        XCTAssertEqual(shared.snapshot.liveLeaseCount, 0)
        XCTAssertEqual(observe(5).status, .recoveryPending)
        XCTAssertEqual(observe(10).optionalAdmission, .allow(upToEstimatedBytes: 100))
        try await second.update([request(3)], retryFailedLoads: true)
        await second.waitForLoads()
        let payload = await second.payload(for: 3)
        XCTAssertEqual(payload, 301)
        XCTAssertEqual(shared.snapshot.peakEstimatedByteCount, 100)
        try await second.update([])
        XCTAssertEqual(shared.snapshot.currentLogicalByteCount, 0)
    }

    func testFailedPromotionPreservesOldGenerationAndReleasesStagingForRetry() async throws {
        let shared = try budget(total: 200)
        let stream = try XCTUnwrap(Stream(maximumSectors: 2, maximumSectorBytes: 100,
                                         maximumResidentBytes: 200, maximumConcurrentLoads: 1,
                                         residencyBudget: shared) { Int($0.generationID) })
        let old = try request(1)
        let new = Stream.Request(id: old.id, origin: old.origin, residentBytes: 100, generationID: 1)
        try await stream.update([old, new])
        await stream.waitForLoads()
        let error = await stream.loadError(for: new)
        XCTAssertEqual(error as? ResourceResidencyBudgetError,
                       .phaseBudgetExceeded(phase: .resident, requiredEstimatedByteCount: 200, limit: 100))
        let visible = await stream.payload(for: old)
        let failed = await stream.payload(for: new)
        XCTAssertEqual(visible, 0)
        XCTAssertNil(failed)
        XCTAssertEqual(shared.snapshot.peakLiveLeaseCount, 2)
        XCTAssertEqual(shared.snapshot.staging.estimatedByteCount, 0)
        XCTAssertEqual(shared.snapshot.resident.estimatedByteCount, 100)
        do {
            try await stream.update([new, new])
            XCTFail("Duplicate generation accepted")
        } catch let error as WorldSectorWindow<Int, Int>.Rejection {
            XCTAssertEqual(error, .duplicateSector)
        }
        XCTAssertEqual(shared.snapshot.liveLeaseCount, 1)
        try await stream.update([new], retryFailedLoads: true)
        await stream.waitForLoads()
        let replacement = await stream.payload(for: new)
        XCTAssertEqual(replacement, 1)
        try await stream.update([])
        XCTAssertEqual(shared.snapshot.liveLeaseCount, 0)
    }

    func testDroppingStreamRetainsStagingUntilNonCooperativeLoaderRetires() async throws {
        let shared = try budget()
        let executor = EngineJobSystem(configuration: try XCTUnwrap(.init(
            maximumConcurrentJobs: 1, maximumQueuedJobs: 1)))
        let started = expectation(description: "loader owns the staging reservation")
        let loader = Loader()
        var stream = Stream(maximumSectors: 1, maximumSectorBytes: 100,
                            maximumResidentBytes: 100, maximumConcurrentLoads: 1,
                            jobSystem: executor, residencyBudget: shared) {
            try await loader.load($0.id, start: started)
        }
        weak var witness = stream
        try await stream?.update([request(1)])
        await fulfillment(of: [started], timeout: 3)
        stream = nil
        XCTAssertNil(witness)
        XCTAssertEqual(shared.snapshot.staging.estimatedByteCount, 100)
        await loader.release()
        let drained = await executor.drain(timeout: 2)
        XCTAssertEqual(drained, .drained)
        XCTAssertEqual(shared.snapshot.liveLeaseCount, 0)
        XCTAssertEqual(shared.snapshot.resident.peakEstimatedByteCount, 0)
    }

    func testRejectedPayloadIsDestroyedWhileStagingStillCharged() async throws {
        final class Payload: Sendable {
            let budget: ResourceResidencyBudget
            let destroyed: ExpectationSignal
            init(_ budget: ResourceResidencyBudget, destroyed: ExpectationSignal) {
                self.budget = budget
                self.destroyed = destroyed
            }
            deinit {
                XCTAssertEqual(budget.snapshot.staging.estimatedByteCount, 100)
                destroyed.fulfill()
            }
        }
        let shared = try budget()
        let destroyed = expectation(description: "rejected payload destroyed")
        let signal = ExpectationSignal(destroyed)
        let stream = try XCTUnwrap(WorldSectorStream<Int, Payload>(
            maximumSectors: 1, maximumSectorBytes: 100, maximumResidentBytes: 100,
            maximumConcurrentLoads: 1, residencyBudget: shared, validate: { _, _ in false }
        ) { _ in Payload(shared, destroyed: signal) })
        try await stream.update([.init(id: 1, origin: try request(1).origin, residentBytes: 100)])
        await stream.waitForLoads()
        await fulfillment(of: [destroyed], timeout: 2)
        XCTAssertEqual(shared.snapshot.liveLeaseCount, 0)
    }

    func testJobRejectionAndInvalidPayloadReturnReservations() async throws {
        let shared = try budget()
        let scheduler = EngineJobSystem(configuration: try XCTUnwrap(.init(
            maximumConcurrentJobs: 1, maximumQueuedJobs: 1, maximumOutstandingMemoryBytes: 50)))
        let rejected = try XCTUnwrap(Stream(maximumSectors: 1, maximumSectorBytes: 100,
                                           maximumResidentBytes: 100, maximumConcurrentLoads: 1,
                                           jobSystem: scheduler, residencyBudget: shared) { _ in 1 })
        try await rejected.update([request(1)])
        let error = await rejected.loadError(for: 1)
        XCTAssertEqual(error as? EngineJobSystemError, .invalidMemoryEstimate)
        XCTAssertEqual(shared.snapshot.liveLeaseCount, 0)
        await scheduler.shutdown()
        let invalid = try XCTUnwrap(Stream(maximumSectors: 1, maximumSectorBytes: 100,
                                          maximumResidentBytes: 100, maximumConcurrentLoads: 1,
                                          residencyBudget: shared, validate: { _, _ in false }) { _ in 1 })
        try await invalid.update([request(1)])
        await invalid.waitForLoads()
        let invalidError = await invalid.loadError(for: 1)
        XCTAssertEqual(invalidError as? Stream.Failure, .payloadDoesNotMatchRequest)
        XCTAssertEqual(shared.snapshot.liveLeaseCount, 0)
        XCTAssertEqual(shared.snapshot.resident.peakEstimatedByteCount, 0)
    }

    func testQueueBackpressureRetriesInOrderAndReleasesReservations() async throws {
        let configuration = try XCTUnwrap(EngineJobSystemConfiguration(
            maximumConcurrentJobs: 1, maximumQueuedJobs: 1, maximumOutstandingMemoryBytes: 1_000))
        let scheduler = EngineJobSystem(configuration: configuration)
        let gate = Loader()
        let started = expectation(description: "Block the sole running job")
        let running = try scheduler.submit(estimatedMemoryBytes: 1) {
            try await gate.load(1, start: started)
        }
        await fulfillment(of: [started], timeout: 3)
        let queued = try scheduler.submit(estimatedMemoryBytes: 1) { 0 }
        let shared = try budget(total: 300, resident: 300)
        let loader = QueueErrorLoader()
        let stream = try XCTUnwrap(Stream(maximumSectors: 3, maximumSectorBytes: 100,
            maximumResidentBytes: 300, maximumConcurrentLoads: 1,
            jobSystem: scheduler, residencyBudget: shared) { try await loader.load($0.id) })
        let requests = try [request(1), request(2), request(3)]
        try await stream.update(requests)
        var usage = await stream.usage
        XCTAssertEqual(usage.deferredCount, 3)
        XCTAssertEqual(usage.loadingCount, 0)
        XCTAssertEqual(shared.snapshot.liveLeaseCount, 0)
        XCTAssertEqual(shared.snapshot.staging.estimatedByteCount, 0)
        let firstError = await stream.loadError(for: 1)
        XCTAssertNil(firstError)
        let rejected = scheduler.metrics.rejectedCount
        try await stream.update(requests)
        XCTAssertEqual(scheduler.metrics.rejectedCount, rejected + 1, "Only one admission attempt per update")
        XCTAssertEqual(shared.snapshot.liveLeaseCount, 0)

        try await stream.update([requests[2], requests[0]])
        usage = await stream.usage
        XCTAssertEqual(usage.deferredCount, 2)
        try await stream.update([])
        usage = await stream.usage
        XCTAssertEqual(usage.deferredCount, 0)
        XCTAssertEqual(shared.snapshot.liveLeaseCount, 0)
        try await stream.update(requests)

        await gate.release()
        _ = try await running.value()
        _ = try await queued.value()
        try await stream.update(requests)
        await stream.waitForLoads()
        usage = await stream.usage
        let calls = await loader.recordedCalls()
        XCTAssertEqual(calls, [1, 2, 3])
        XCTAssertEqual(usage.deferredCount, 0)
        XCTAssertEqual(usage.residentCount, 2)
        XCTAssertEqual(usage.loadingCount, 0)
        XCTAssertEqual(shared.snapshot.staging.estimatedByteCount, 0)
        XCTAssertEqual(shared.snapshot.resident.estimatedByteCount, 200)
        let genuineError = await stream.loadError(for: 2)
        XCTAssertEqual(genuineError as? EngineJobSystemError, .queueFull(limit: 42))

        try await stream.update(requests)
        await stream.waitForLoads()
        let unchangedCalls = await loader.recordedCalls()
        XCTAssertEqual(unchangedCalls, [1, 2, 3], "Loader failures remain sticky")
        try await stream.update(requests, retryFailedLoads: true)
        await stream.waitForLoads()
        let retriedCalls = await loader.recordedCalls()
        XCTAssertEqual(retriedCalls, [1, 2, 3, 2])
        XCTAssertEqual(shared.snapshot.resident.estimatedByteCount, 300)
        try await stream.update([])
        XCTAssertEqual(shared.snapshot.liveLeaseCount, 0)
        await scheduler.shutdown()
    }

    func testRuntimeQueueDeferralRecoversAndShutdownClearsDeferredState() async throws {
        let configuration = try XCTUnwrap(EngineJobSystemConfiguration(
            maximumConcurrentJobs: 1, maximumQueuedJobs: 1, maximumOutstandingMemoryBytes: 1_000))
        let runtime = EngineRuntime(configuration: .nativeLab, jobSystemConfiguration: configuration)
        try runtime.start()
        let gate = Loader()
        let started = expectation(description: "Block runtime executor")
        let running = try runtime.submitJob(estimatedMemoryBytes: 1) {
            try await gate.load(1, start: started)
        }
        await fulfillment(of: [started], timeout: 3)
        let queued = try runtime.submitJob(estimatedMemoryBytes: 1) { 0 }
        let shared = try budget(total: 200, resident: 200)
        let stream = try XCTUnwrap(Stream(maximumSectors: 2, maximumSectorBytes: 100,
            maximumResidentBytes: 200, maximumConcurrentLoads: 1,
            runtime: runtime, residencyBudget: shared) { $0.id })
        let first = try request(1)
        try await stream.update([first])
        var usage = await stream.usage
        XCTAssertEqual(usage.deferredCount, 1)
        XCTAssertEqual(shared.snapshot.liveLeaseCount, 0)
        await gate.release()
        _ = try await running.value()
        _ = try await queued.value()
        try await stream.update([first])
        await stream.waitForLoads()
        usage = await stream.usage
        XCTAssertEqual(usage.residentCount, 1)
        XCTAssertEqual(usage.deferredCount, 0)
        XCTAssertEqual(shared.snapshot.resident.estimatedByteCount, 100)

        let gateAgain = Loader()
        let startedAgain = expectation(description: "Block runtime executor before shutdown")
        _ = try runtime.submitJob(estimatedMemoryBytes: 1) {
            try await gateAgain.load(1, start: startedAgain)
        }
        await fulfillment(of: [startedAgain], timeout: 3)
        _ = try runtime.submitJob(estimatedMemoryBytes: 1) { 0 }
        try await stream.update([request(2)])
        usage = await stream.usage
        XCTAssertEqual(usage.deferredCount, 1)
        XCTAssertEqual(shared.snapshot.liveLeaseCount, 0)
        runtime.stopAdmission()
        do {
            try await stream.update([request(2)])
            XCTFail("Stopped runtime accepted sector update")
        } catch let error as WorldSectorStreamError {
            XCTAssertEqual(error, .stopped)
        }
        usage = await stream.usage
        XCTAssertEqual(usage.deferredCount, 0)
        await gateAgain.release()
        let drained = await runtime.shutdownAndDrain(timeout: 3)
        XCTAssertEqual(drained, .drained)
        _ = runtime.shutdown()
        XCTAssertEqual(shared.snapshot.liveLeaseCount, 0)
    }

    func testSmallSectorLoadsWhileCanceledReservationBlocksLargerSector() async throws {
        let loader = Loader()
        let started = expectation(description: "initial load holds 100 bytes")
        let smallStarted = expectation(description: "small load fits before retirement")
        let signal = ExpectationSignal(smallStarted)
        let stream = try XCTUnwrap(Stream(maximumSectors: 3, maximumSectorBytes: 100,
                                         maximumResidentBytes: 150, maximumConcurrentLoads: 2) {
            if $0.id == 4 { signal.fulfill() }
            return try await loader.load($0.id, start: $0.id == 1 ? started : nil)
        })
        let first = try request(1)
        let small = Stream.Request(id: 4, origin: first.origin, residentBytes: 50)
        try await stream.update([first])
        await fulfillment(of: [started], timeout: 3)
        try await stream.update([request(3), small])
        await fulfillment(of: [smallStarted], timeout: 3)
        let early = await loader.attempts(3)
        XCTAssertEqual(early, 0)
        await loader.release()
        await stream.waitForLoads()
        let settled = await stream.usage
        XCTAssertEqual(settled.residentBytes, 150)
        XCTAssertEqual(settled.loadingBytes, 0)
        let largePayload = await stream.payload(for: 3)
        let smallPayload = await stream.payload(for: 4)
        XCTAssertEqual(largePayload, 301)
        XCTAssertEqual(smallPayload, 401)
    }

    func testCanceledLoaderKeepsBudgetAndItsResultIsNeverAdmitted() async throws {
        let loader = Loader()
        let started = expectation(description: "the initial load has started")
        let stream = try XCTUnwrap(Stream(maximumSectors: 2, maximumSectorBytes: 100,
                                         maximumResidentBytes: 100, maximumConcurrentLoads: 2) {
            try await loader.load($0.id, start: $0.id == 1 ? started : nil)
        })
        let first = try request(1)
        try await stream.update([first])
        await fulfillment(of: [started], timeout: 3)
        try await stream.update([request(2)])
        let pending = await stream.usage
        XCTAssertEqual(pending.loadingBytes, 100)
        XCTAssertEqual(pending.loadingCount, 1)
        XCTAssertEqual(pending.residentCount, 0)
        let premature = await loader.attempts(2)
        XCTAssertEqual(premature, 0)

        // Reenter before the old task returns. The old result is still obsolete.
        try await stream.update([first])
        await loader.release()
        await stream.waitForLoads()
        let visible = await stream.payload(for: 1)
        let cancellation = await loader.observedCancellation
        let settled = await stream.usage
        XCTAssertEqual(visible, 102)
        XCTAssertTrue(cancellation)
        XCTAssertEqual(settled.loadingCount, 0)
        XCTAssertEqual(settled.loadingBytes, 0)
        XCTAssertEqual(settled.residentBytes, 100)
        XCTAssertEqual(settled.residentCount, 1)
    }

    func testRepeatedCancellationEvictionAndReentryRecoversWithNoStalePayloadOrBytes() async throws {
        let shared = try budget()
        let cycles = 24
        let startExpectations = (1...(cycles * 2)).map { expectation(description: "load attempt \($0) started") }
        let loader = ChurnLoader(starts: startExpectations.map(ExpectationSignal.init))
        let stream = try XCTUnwrap(Stream(maximumSectors: 1, maximumSectorBytes: 100,
                                         maximumResidentBytes: 100, maximumConcurrentLoads: 1,
                                         residencyBudget: shared) {
            await loader.load($0.id)
        })
        let request = try request(7)
        var attempt = 0

        for cycle in 0..<cycles {
            let staleAttempt = attempt + 1
            try await stream.update([request])
            await fulfillment(of: [startExpectations[attempt]], timeout: 3)
            attempt += 1

            try await stream.update([])
            XCTAssertEqual(shared.snapshot.staging.estimatedByteCount, 100)
            let evictedPending = await stream.usage
            XCTAssertEqual(evictedPending.residentCount, 0)
            XCTAssertEqual(evictedPending.residentBytes, 0)
            XCTAssertEqual(evictedPending.loadingCount, 1)
            XCTAssertEqual(evictedPending.loadingBytes, 100)

            try await stream.update([request])
            let attemptsBeforeStaleReturn = await loader.attemptCount()
            XCTAssertEqual(attemptsBeforeStaleReturn, staleAttempt,
                           "Reentry bypassed the still-running canceled load in cycle \(cycle)")
            let beforeStaleReturn = await stream.payload(for: request)
            XCTAssertNil(beforeStaleReturn, "Canceled payload became visible before completion")

            await loader.release(staleAttempt)
            await fulfillment(of: [startExpectations[attempt]], timeout: 3)
            let staleWasCancelled = await loader.wasCancelled(staleAttempt)
            XCTAssertEqual(staleWasCancelled, true)
            let afterStaleReturn = await stream.payload(for: request)
            XCTAssertNil(afterStaleReturn, "Stale completion was published in cycle \(cycle)")
            let reloading = await stream.usage
            XCTAssertEqual(reloading.residentCount, 0)
            XCTAssertEqual(reloading.residentBytes, 0)
            XCTAssertEqual(reloading.loadingCount, 1)
            XCTAssertEqual(reloading.loadingBytes, 100)

            attempt += 1
            let currentAttempt = attempt
            await loader.release(currentAttempt)
            await stream.waitForLoads()
            let visible = await stream.payload(for: request)
            let settled = await stream.usage
            XCTAssertEqual(visible, request.id * 100 + currentAttempt)
            XCTAssertEqual(settled.residentCount, 1)
            XCTAssertEqual(settled.residentBytes, 100)
            XCTAssertEqual(settled.loadingCount, 0)
            XCTAssertEqual(settled.loadingBytes, 0)

            try await stream.update([])
            XCTAssertEqual(shared.snapshot.liveLeaseCount, 0)
            let afterEviction = await stream.payload(for: request)
            XCTAssertNil(afterEviction, "Evicted payload remained visible in cycle \(cycle)")
            let drained = await stream.usage
            XCTAssertEqual(drained.residentCount, 0)
            XCTAssertEqual(drained.residentBytes, 0)
            XCTAssertEqual(drained.loadingCount, 0)
            XCTAssertEqual(drained.loadingBytes, 0)
        }

        let finalAttempts = await loader.attemptCount()
        XCTAssertEqual(finalAttempts, cycles * 2)
    }

    func testFailedLoadCanRetryWithoutReloadingResidents() async throws {
        let loader = Loader()
        let stream = try XCTUnwrap(Stream(maximumSectors: 3, maximumSectorBytes: 100,
                                         maximumResidentBytes: 300, maximumConcurrentLoads: 2) {
            try await loader.load($0.id)
        })
        let first = try request(1)
        let second = try request(2)
        try await verifyRejectedWindowPreservesFailure(stream, first: first, second: second)
        let third = try request(3)
        try await stream.update([first, second, third])
        await stream.waitForLoads()
        let failedAttempts = await loader.attempts(2)
        XCTAssertEqual(failedAttempts, 1)
        try await stream.update([first, second, third], retryFailedLoads: true)
        await stream.waitForLoads()
        await verifyRecoveredWindow(stream, loader: loader, origin: second.origin)
    }

    private func verifyRejectedWindowPreservesFailure(_ stream: Stream, first: Stream.Request,
                                                       second: Stream.Request) async throws {
        try await stream.update([first, second])
        await stream.waitForLoads()
        let firstError = await stream.loadError(for: 2)
        XCTAssertEqual(firstError as? FixtureError, .unavailable)

        do {
            try await stream.update([second, second])
            XCTFail("duplicate sectors were accepted")
        } catch let error as WorldSectorWindow<Int, Int>.Rejection {
            XCTAssertEqual(error, .duplicateSector)
        }
        let retained = await stream.payload(for: 1)
        let retainedError = await stream.loadError(for: 2)
        XCTAssertEqual(retained, 101)
        XCTAssertEqual(retainedError as? FixtureError, .unavailable)
    }

    private func verifyRecoveredWindow(_ stream: Stream, loader: Loader, origin: WorldPosition) async {
        let visible = await stream.payload(for: 2)
        let final = await stream.usage
        let firstAttempts = await loader.attempts(1)
        let finalError = await stream.loadError(for: 2)
        let local = await stream.localOrigin(for: 3, relativeTo: origin, maximumAxisOffsetMeters: 101)
        XCTAssertEqual(visible, 202)
        XCTAssertEqual(firstAttempts, 1)
        XCTAssertEqual(final.residentCount, 3)
        XCTAssertEqual(final.residentBytes, 300)
        XCTAssertEqual(final.loadingCount, 0)
        XCTAssertNil(finalError)
        XCTAssertEqual(local, [100, 0, 0])
    }

    func testRuntimeOwnedLoadCannotPublishAfterAnOldSessionReturnsLate() async throws {
        let jobConfiguration = try XCTUnwrap(EngineJobSystemConfiguration(
            maximumConcurrentJobs: 1, maximumQueuedJobs: 2, activeProcessorCount: 1
        ))
        let firstRuntime = EngineRuntime(configuration: .nativeLab,
                                         jobSystemConfiguration: jobConfiguration)
        try firstRuntime.start()
        let shared = try budget()
        let oldLoader = Loader()
        let oldStarted = expectation(description: "old session load started")
        let oldStream = try XCTUnwrap(Stream(maximumSectors: 2, maximumSectorBytes: 100,
                                             maximumResidentBytes: 100, maximumConcurrentLoads: 1,
                                             runtime: firstRuntime, residencyBudget: shared) {
            try await oldLoader.load($0.id, start: oldStarted)
        })
        let request = try request(1)
        try await oldStream.update([request])
        await fulfillment(of: [oldStarted], timeout: 3)

        let timedOut = await firstRuntime.shutdownAndDrain(timeout: 0.01)
        XCTAssertEqual(timedOut, .timedOut(runningJobCount: 1))
        XCTAssertEqual(shared.snapshot.staging.estimatedByteCount, 100)
        do {
            try await oldStream.update([request])
            XCTFail("a stopped runtime stream accepted another request")
        } catch let error as WorldSectorStreamError {
            XCTAssertEqual(error, .stopped)
        }

        let secondRuntime = EngineRuntime(configuration: .nativeLab,
                                          jobSystemConfiguration: jobConfiguration)
        try secondRuntime.start()
        let newLoader = Loader()
        let newStream = try XCTUnwrap(Stream(maximumSectors: 2, maximumSectorBytes: 100,
                                             maximumResidentBytes: 100, maximumConcurrentLoads: 1,
                                             runtime: secondRuntime) {
            try await newLoader.load($0.id)
        })
        try await newStream.update([request])
        await newStream.waitForLoads()
        let newPayloadBeforeLateReturn = await newStream.payload(for: 1)
        XCTAssertEqual(newPayloadBeforeLateReturn, 101)

        await oldLoader.release()
        let firstDrain = await firstRuntime.shutdownAndDrain(timeout: 2)
        XCTAssertEqual(firstDrain, .drained)
        XCTAssertEqual(shared.snapshot.liveLeaseCount, 0)
        _ = firstRuntime.shutdown()
        let oldPayload = await oldStream.payload(for: 1)
        let newPayloadAfterLateReturn = await newStream.payload(for: 1)
        XCTAssertNil(oldPayload)
        XCTAssertEqual(newPayloadAfterLateReturn, 101)
        let secondDrain = await secondRuntime.shutdownAndDrain(timeout: 2)
        XCTAssertEqual(secondDrain, .drained)
        _ = secondRuntime.shutdown()
        XCTAssertEqual(firstRuntime.jobMetrics?.runningJobCount, 0)
        XCTAssertEqual(secondRuntime.jobMetrics?.runningJobCount, 0)
    }

    func testValidatorCanStopRuntimeWithoutPublishingItsLateResult() async throws {
        let jobConfiguration = try XCTUnwrap(EngineJobSystemConfiguration(
            maximumConcurrentJobs: 1, maximumQueuedJobs: 2, activeProcessorCount: 1
        ))
        let runtime = EngineRuntime(configuration: .nativeLab,
                                    jobSystemConfiguration: jobConfiguration)
        try runtime.start()
        let stream = try XCTUnwrap(Stream(maximumSectors: 2, maximumSectorBytes: 100,
                                          maximumResidentBytes: 100, maximumConcurrentLoads: 1,
                                          runtime: runtime,
                                          validate: { _, _ in
            runtime.stopAdmission()
            return true
        }) { _ in 42 })
        let request = try request(1)
        try await stream.update([request])
        await stream.waitForLoads()

        let payload = await stream.payload(for: request)
        XCTAssertNil(payload)
        XCTAssertEqual(runtime.state, .stopping)
        let drained = await runtime.shutdownAndDrain(timeout: 2)
        XCTAssertEqual(drained, .drained)
        _ = runtime.shutdown()
        XCTAssertEqual(runtime.state, .stopped)
    }

    func testRemovedPayloadCanReenterStopAdmissionWithoutDeadlocking() async throws {
        let jobConfiguration = try XCTUnwrap(EngineJobSystemConfiguration(
            maximumConcurrentJobs: 1, maximumQueuedJobs: 2, activeProcessorCount: 1
        ))
        let runtime = EngineRuntime(configuration: .nativeLab,
                                    jobSystemConfiguration: jobConfiguration)
        try runtime.start()
        let payloadReleased = expectation(description: "removed payload deinitialized")
        let signal = ExpectationSignal(payloadReleased)
        let stream = try XCTUnwrap(WorldSectorStream<Int, ShutdownOnDeinitPayload>(
            maximumSectors: 2, maximumSectorBytes: 100, maximumResidentBytes: 100,
            maximumConcurrentLoads: 1, runtime: runtime
        ) { _ in
            ShutdownOnDeinitPayload(runtime: runtime, signal: signal)
        })
        let origin = try XCTUnwrap(WorldPosition(meters: [100, 0, 0]))
        let request = WorldSectorStream<Int, ShutdownOnDeinitPayload>.Request(
            id: 1, origin: origin, residentBytes: 100
        )
        try await stream.update([request])
        await stream.waitForLoads()
        try await stream.update([])
        await fulfillment(of: [payloadReleased], timeout: 3)

        XCTAssertEqual(runtime.state, .stopping)
        let drained = await runtime.shutdownAndDrain(timeout: 2)
        XCTAssertEqual(drained, .drained)
        _ = runtime.shutdown()
        XCTAssertEqual(runtime.state, .stopped)
    }
}
