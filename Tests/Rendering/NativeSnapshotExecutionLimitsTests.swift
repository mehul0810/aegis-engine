import AegisCore
import Foundation
@testable import AegisPlatform
import XCTest

@MainActor
final class NativeSnapshotExecutionLimitsTests: XCTestCase {
    func testValidatedFrameLimitsAndHostWorkerCount() throws {
        let jobs = try XCTUnwrap(EngineJobSystemConfiguration(maximumConcurrentJobs: 1,
            maximumQueuedJobs: 1, maximumOutstandingMemoryBytes: 1024))
        for count in [Int.min, 0, 4, Int.max] {
            XCTAssertNil(NativeSnapshotExecutionLimits(jobs: jobs, maximumFramesInFlight: count))
        }
        for count in 1...NativeSnapshotExecutionLimits.maximumFrameLimit {
            XCTAssertEqual(NativeSnapshotExecutionLimits(jobs: jobs, maximumFramesInFlight: count)?.maximumFramesInFlight, count)
        }
        // A job config validated for a more capable machine is not sufficient
        // on this host; the real processor count must still admit its workers.
        let processors = ProcessInfo.processInfo.activeProcessorCount
        if processors < EngineJobSystemConfiguration.maximumWorkerCountLimit {
            let foreign = try XCTUnwrap(EngineJobSystemConfiguration(maximumConcurrentJobs: processors + 1,
                maximumQueuedJobs: 1, activeProcessorCount: processors + 1))
            XCTAssertNil(NativeSnapshotExecutionLimits(jobs: foreign, maximumFramesInFlight: 1))
        }
    }

    func testRuntimeHonorsGameJobAndNativeFrameLimitsAcrossSessions() async throws {
        for (frames, bytes) in [(1, 1024), (2, 2048)] {
            let jobs = try XCTUnwrap(EngineJobSystemConfiguration(maximumConcurrentJobs: 1,
                maximumQueuedJobs: 1, maximumOutstandingMemoryBytes: bytes))
            let limits = try XCTUnwrap(NativeSnapshotExecutionLimits(jobs: jobs, maximumFramesInFlight: frames))
            let config = try XCTUnwrap(EngineConfiguration(maximumOwnedResources: 1))
            let runtime = try makeNativeSnapshotRuntime(configuration: config,
                rendererSubsystem: EngineSubsystem(identifier: "renderer", start: {}, stop: {}),
                executionLimits: limits)
            let lifecycle = NativeHostLifecycle(runtime: runtime, maximumFramesInFlight: limits.maximumFramesInFlight)
            try lifecycle.start()
            XCTAssertThrowsError(try runtime.submitJob(estimatedMemoryBytes: bytes + 1) { 1 }) {
                XCTAssertEqual($0 as? EngineJobSystemError, .invalidMemoryEstimate)
            }
            let admitted = try runtime.submitJob(estimatedMemoryBytes: bytes) { 42 }
            let value = try await admitted.value()
            XCTAssertEqual(value, 42)
            XCTAssertEqual(runtime.jobMetrics?.peakReservedMemoryBytes, bytes)

            let tracker = lifecycle.submissions
            var tickets = [NativeFrameSubmissions.Ticket]()
            for _ in 0..<frames { tickets.append(try XCTUnwrap(tracker.reserve())) }
            XCTAssertNil(tracker.reserve())
            for ticket in tickets { XCTAssertTrue(tracker.submit(ticket)) }
            XCTAssertEqual(tracker.metrics.pendingCount, frames)
            XCTAssertNil(tracker.reserve())
            tracker.complete(tickets[0])
            let replacement = try XCTUnwrap(tracker.reserve())
            XCTAssertTrue(tracker.submit(replacement))
            tracker.complete(tickets[0]) // old completion cannot release the replacement
            XCTAssertEqual(tracker.metrics.pendingCount, frames)
            for ticket in tickets.dropFirst() { tracker.complete(ticket) }
            tracker.complete(replacement)
            guard case .stopped = await lifecycle.shutdown(timeout: 2) else {
                XCTFail("session did not retire")
                continue
            }
            XCTAssertEqual(runtime.state, .stopped)
            XCTAssertEqual(tracker.metrics.pendingCount, 0)
            XCTAssertNil(tracker.reserve())
        }
    }

    func testDefaultFrameSlotsAndForeignTicketsRemainSafeWithDifferentCaps() throws {
        let original = NativeFrameSubmissions()
        let first = try XCTUnwrap(original.reserve())
        let second = try XCTUnwrap(original.reserve())
        let third = try XCTUnwrap(original.reserve())
        XCTAssertNil(original.reserve())
        XCTAssertTrue(original.submit(third))
        let limited = NativeFrameSubmissions(maximumInFlight: 1)
        let local = try XCTUnwrap(limited.reserve())
        XCTAssertFalse(limited.submit(third))
        limited.complete(third)
        limited.abandon(third)
        XCTAssertNil(limited.reserve())
        limited.abandon(local)
        original.abandon(first)
        original.abandon(second)
        original.complete(third)
        XCTAssertEqual(original.metrics.pendingCount, 0)
    }
}
