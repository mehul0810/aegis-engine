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

    private func request(_ id: Int) throws -> Stream.Request {
        let origin = try XCTUnwrap(WorldPosition(meters: [1e12 + Double(id) * 100, 0, 0]))
        return .init(id: id, origin: origin, residentBytes: 100)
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
        let cycles = 24
        let startExpectations = (1...(cycles * 2)).map { expectation(description: "load attempt \($0) started") }
        let loader = ChurnLoader(starts: startExpectations.map(ExpectationSignal.init))
        let stream = try XCTUnwrap(Stream(maximumSectors: 1, maximumSectorBytes: 100,
                                         maximumResidentBytes: 100, maximumConcurrentLoads: 1) {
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

        let third = try request(3)
        try await stream.update([first, second, third])
        await stream.waitForLoads()
        let failedAttempts = await loader.attempts(2)
        XCTAssertEqual(failedAttempts, 1)
        try await stream.update([first, second, third], retryFailedLoads: true)
        await stream.waitForLoads()
        let visible = await stream.payload(for: 2)
        let final = await stream.usage
        let firstAttempts = await loader.attempts(1)
        let finalError = await stream.loadError(for: 2)
        let local = await stream.localOrigin(for: 3, relativeTo: second.origin, maximumAxisOffsetMeters: 101)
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
        let oldLoader = Loader()
        let oldStarted = expectation(description: "old session load started")
        let oldStream = try XCTUnwrap(Stream(maximumSectors: 2, maximumSectorBytes: 100,
                                             maximumResidentBytes: 100, maximumConcurrentLoads: 1,
                                             runtime: firstRuntime) {
            try await oldLoader.load($0.id, start: oldStarted)
        })
        let request = try request(1)
        try await oldStream.update([request])
        await fulfillment(of: [oldStarted], timeout: 3)

        let timedOut = await firstRuntime.shutdownAndDrain(timeout: 0.01)
        XCTAssertEqual(timedOut, .timedOut(runningJobCount: 1))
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
