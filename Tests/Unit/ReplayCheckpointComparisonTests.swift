import AegisCore
import XCTest

final class ReplayCheckpointComparisonTests: XCTestCase {
    private func checkpoint(_ tick: UInt32, _ subsystem: String, _ value: Int64) -> ReplayStateCheckpoint {
        ReplayStateCheckpoint(tick: tick, subsystem: subsystem, value: value)
    }

    func testMatchedCheckpointsAreDeterministicAndCounted() throws {
        let trace = [
            checkpoint(1, "physics", 12),
            checkpoint(1, "world", 3),
            checkpoint(4, "physics", 18)
        ]

        let first = try ReplayCheckpointComparator.compare(expected: trace, actual: trace)
        XCTAssertEqual(first, .matched(checkpointCount: 3))
        XCTAssertEqual(try ReplayCheckpointComparator.compare(expected: trace, actual: trace), first)
    }

    func testReportsFirstChangedTickAndSubsystemOnly() throws {
        let expected = [
            checkpoint(1, "physics", 12),
            checkpoint(1, "world", 3),
            checkpoint(4, "physics", 18)
        ]
        let actual = [
            checkpoint(1, "physics", 12),
            checkpoint(1, "world", 4),
            checkpoint(4, "physics", 99)
        ]

        guard case let .diverged(first) = try ReplayCheckpointComparator.compare(
            expected: expected, actual: actual) else {
            return XCTFail("Expected the changed checkpoint to be reported")
        }
        XCTAssertEqual(first.tick, 1)
        XCTAssertEqual(first.subsystem, "world")
        XCTAssertEqual(first.kind, .stateChanged)
    }

    func testReportsFirstMissingOrUnexpectedCheckpoint() throws {
        let expected = [
            checkpoint(1, "ai", 2),
            checkpoint(1, "physics", 12),
            checkpoint(2, "world", 3)
        ]
        let missing = [
            checkpoint(1, "physics", 12),
            checkpoint(2, "world", 3)
        ]
        guard case let .diverged(missingFirst) = try ReplayCheckpointComparator.compare(
            expected: expected, actual: missing) else {
            return XCTFail("Expected the missing checkpoint to be reported")
        }
        XCTAssertEqual(missingFirst.tick, 1)
        XCTAssertEqual(missingFirst.subsystem, "ai")
        XCTAssertEqual(missingFirst.kind, .missingFromActual)

        let unexpected = [
            checkpoint(1, "ai", 2),
            checkpoint(1, "physics", 12)
        ]
        guard case let .diverged(unexpectedFirst) = try ReplayCheckpointComparator.compare(
            expected: [checkpoint(1, "physics", 12)], actual: unexpected) else {
            return XCTFail("Expected the extra checkpoint to be reported")
        }
        XCTAssertEqual(unexpectedFirst.tick, 1)
        XCTAssertEqual(unexpectedFirst.subsystem, "ai")
        XCTAssertEqual(unexpectedFirst.kind, .unexpectedInActual)
    }

    func testRejectsUnorderedAndDuplicateCheckpoints() {
        XCTAssertThrowsError(try ReplayCheckpointComparator.compare(
            expected: [checkpoint(2, "physics", 4), checkpoint(1, "world", 5)],
            actual: [])) {
            XCTAssertEqual($0 as? ReplayCheckpointComparisonError, .outOfOrder)
        }
        XCTAssertThrowsError(try ReplayCheckpointComparator.compare(
            expected: [checkpoint(1, "world", 5), checkpoint(1, "physics", 4)],
            actual: [])) {
            XCTAssertEqual($0 as? ReplayCheckpointComparisonError, .outOfOrder)
        }
        XCTAssertThrowsError(try ReplayCheckpointComparator.compare(
            expected: [checkpoint(1, "physics", 4), checkpoint(1, "physics", 4)],
            actual: [])) {
            XCTAssertEqual($0 as? ReplayCheckpointComparisonError,
                           .duplicate(tick: 1, subsystem: "physics"))
        }
    }

    func testRejectsInvalidTickSubsystemAndOversizedTrace() {
        XCTAssertThrowsError(try ReplayCheckpointComparator.compare(
            expected: [checkpoint(0, "physics", 4)], actual: [])) {
            XCTAssertEqual($0 as? ReplayCheckpointComparisonError, .invalidTick)
        }
        for identifier in ["", "has space", "nonascii-☃", String(repeating: "x", count: 65)] {
            XCTAssertThrowsError(try ReplayCheckpointComparator.compare(
                expected: [checkpoint(1, identifier, 4)], actual: [])) {
                XCTAssertEqual($0 as? ReplayCheckpointComparisonError, .invalidSubsystem)
            }
        }
        let oversized = Array(repeating: checkpoint(1, "physics", 4),
                              count: ReplayCheckpointComparator.maximumCheckpoints + 1)
        XCTAssertThrowsError(try ReplayCheckpointComparator.compare(expected: oversized, actual: [])) {
            XCTAssertEqual($0 as? ReplayCheckpointComparisonError,
                           .tooManyCheckpoints(limit: ReplayCheckpointComparator.maximumCheckpoints))
        }
    }
}
