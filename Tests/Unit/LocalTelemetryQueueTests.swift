import Foundation
@testable import AegisCore
import XCTest

final class LocalTelemetryQueueTests: XCTestCase {
    private typealias Queue = LocalTelemetryQueue

    private func metrics(queued: Int = 13, running: Int = 1) -> EngineJobSystemMetrics {
        // Synthetic numbers only; no machine or runtime sampling.
        EngineJobSystemMetrics(queuedJobCount: queued, runningJobCount: running,
            submittedCount: 123_456_789, succeededCount: 100, failedCount: 35,
            cancelledCount: 23, rejectedCount: 1, peakQueueDepth: 80,
            cumulativeQueueWaitNanoseconds: 987_654_321, maximumQueueWaitNanoseconds: 584_123_456,
            measuredExecutionCount: 123, cumulativeExecutionNanoseconds: 765_432_101,
            maximumExecutionNanoseconds: 123_456_781, reservedMemoryBytes: 345_678_901,
            peakReservedMemoryBytes: 876_543_210)
    }

    func testConsentIsLocalExplicitAndWithdrawalClearsOwnedRecords() throws {
        let queue = try XCTUnwrap(Queue(maximumRecords: 2, retentionSeconds: 30))
        let other = try XCTUnwrap(Queue(maximumRecords: 2, retentionSeconds: 30))
        let foreign = try XCTUnwrap(other.beginLocalRecording(monotonicSeconds: 0))

        XCTAssertEqual(queue.recordFault(.gpuOperationFailed, consent: foreign, monotonicSeconds: 1),
                       .disabledOrStaleConsent)
        XCTAssertNil(queue.snapshot(consent: foreign, monotonicSeconds: 1))
        let consent = try XCTUnwrap(queue.beginLocalRecording(monotonicSeconds: 10))
        XCTAssertNil(queue.beginLocalRecording(monotonicSeconds: 10))
        XCTAssertEqual(queue.recordFault(.gpuOperationFailed, consent: consent, monotonicSeconds: 10), .recorded)
        XCTAssertEqual(queue.snapshot(consent: consent, monotonicSeconds: 10)?.records, [.fault(.gpuOperationFailed)])
        XCTAssertFalse(queue.withdraw(foreign))
        XCTAssertTrue(queue.withdraw(consent))
        XCTAssertNil(queue.snapshot(consent: consent, monotonicSeconds: 11))
        XCTAssertEqual(queue.recordFault(.resourceRefused, consent: consent, monotonicSeconds: 11),
                       .disabledOrStaleConsent)
        let renewed = try XCTUnwrap(queue.beginLocalRecording(monotonicSeconds: 0))
        XCTAssertEqual(queue.snapshot(consent: renewed, monotonicSeconds: 0)?.records, [])
        XCTAssertFalse(queue.withdraw(consent))
        XCTAssertEqual(queue.recordFault(.resourceRefused, consent: renewed, monotonicSeconds: 0), .recorded)
    }

    func testFIFOExpiryClockRefusalAndExhaustionSafeAge() throws {
        XCTAssertNil(Queue(maximumRecords: 0, retentionSeconds: 1))
        XCTAssertNil(Queue(maximumRecords: 1025, retentionSeconds: 1))
        XCTAssertNil(Queue(maximumRecords: 1, retentionSeconds: 0))
        XCTAssertNil(Queue(maximumRecords: 1, retentionSeconds: 86_401))
        let queue = try XCTUnwrap(Queue(maximumRecords: 2, retentionSeconds: 5))
        let consent = try XCTUnwrap(queue.beginLocalRecording(monotonicSeconds: 10))
        XCTAssertEqual(queue.recordFault(.resourceRefused, consent: consent, monotonicSeconds: 10), .recorded)
        XCTAssertEqual(queue.recordFault(.dependencyFailed, consent: consent, monotonicSeconds: 11), .recorded)
        XCTAssertEqual(queue.recordFault(.gpuOperationFailed, consent: consent, monotonicSeconds: 12), .recordedEvictingOldest)
        XCTAssertEqual(queue.recordFault(.internalContract, consent: consent, monotonicSeconds: 11),
                       .invalidInputOrClock)
        XCTAssertNil(queue.snapshot(consent: consent, monotonicSeconds: 11))
        XCTAssertEqual(queue.snapshot(consent: consent, monotonicSeconds: 15)?.records,
                       [.fault(.dependencyFailed),.fault(.gpuOperationFailed)])
        XCTAssertTrue(queue.expire(consent: consent, monotonicSeconds: 16))
        XCTAssertEqual(queue.snapshot(consent: consent, monotonicSeconds: 16)?.records, [.fault(.gpuOperationFailed)])
        XCTAssertEqual(queue.snapshot(consent: consent, monotonicSeconds: 17)?.records, [])
        XCTAssertEqual(queue.recordFault(.resourceRefused, consent: consent, monotonicSeconds: UInt64.max - 1), .recorded)
        XCTAssertEqual(queue.snapshot(consent: consent, monotonicSeconds: UInt64.max)?.records, [.fault(.resourceRefused)])
        XCTAssertTrue(queue.withdraw(consent))
    }

    func testAllowlistedSummaryRedactsExactNumbersAndErrorIDs() throws {
        let queue = try XCTUnwrap(Queue(maximumRecords: 5, retentionSeconds: 50))
        let consent = try XCTUnwrap(queue.beginLocalRecording(monotonicSeconds: 100_001))
        let stats = try XCTUnwrap(FrameStatistics(milliseconds: [16,16,16,16,40], budget: 33.34))
        XCTAssertEqual(queue.recordFrames(stats, consent: consent, monotonicSeconds: 100_002), .recorded)
        XCTAssertEqual(queue.recordJobs(metrics(), consent: consent, monotonicSeconds: 100_003), .recorded)
        XCTAssertEqual(queue.recordJobs(metrics(queued: -1), consent: consent, monotonicSeconds: 100_004),
                       .invalidInputOrClock)
        XCTAssertEqual(queue.recordJobFault(.dependencyFailed(jobIdentifier: 112_233_445),
                                             consent: consent, monotonicSeconds: 100_004), .recorded)
        XCTAssertEqual(queue.recordRuntimeFault(.ownedResourceLimitReached(limit: 987_654),
                                                 consent: consent, monotonicSeconds: 100_005), .recorded)
        let snapshot = try XCTUnwrap(queue.snapshot(consent: consent, monotonicSeconds: 100_005))
        XCTAssertEqual(snapshot.schemaVersion, 1)
        XCTAssertEqual(snapshot.records.count, 4)
        guard case let .frames(frame) = snapshot.records[0], case let .jobs(jobs) = snapshot.records[1] else {
            return XCTFail("incorrect summary cases")
        }
        XCTAssertEqual(frame.sampleCount, .oneToSeven)
        XCTAssertEqual(frame.p95, .under50MS)
        XCTAssertEqual(frame.misses, .under25Percent)
        XCTAssertEqual(jobs.queued, .eightTo31)
        XCTAssertEqual(jobs.running, .oneToSeven)
        XCTAssertEqual(jobs.failures, .thirtyTwoTo127)
        XCTAssertEqual(jobs.refusals, .oneToSeven)
        XCTAssertEqual(snapshot.records[2], .fault(.dependencyFailed))
        XCTAssertEqual(snapshot.records[3], .fault(.resourceRefused))
        let json = String(decoding: try JSONEncoder().encode(snapshot), as: UTF8.self)
        for privateValue in ["112233445", "987654", "100005", "123456789", "345678901",
                             "cumulativeQueue", "reservedMemory", "jobIdentifier", "recordedAt", "identity"] {
            XCTAssertFalse(json.contains(privateValue))
        }
    }
}
