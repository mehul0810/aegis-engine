import AegisCore
import XCTest

final class ResourceResidencyAdmissionBatchTests: XCTestCase {
    func testWholeSetChecksAllPhasesAndLeavesNoFalsePeakOnRefusal() throws {
        let limits = try XCTUnwrap(ResourceResidencyBudgetLimits(maximumDecodePeakEstimatedBytes: 100,
            maximumStagingEstimatedBytes: 50, maximumResidentEstimatedBytes: 100,
            maximumInFlightRetirementEstimatedBytes: 100, maximumTotalEstimatedBytes: 100,
            maximumTotalLogicalBytes: 100, maximumLiveLeaseCount: 3))
        let ledger = ResourceResidencyBudget(limits: limits)
        func estimate(_ bytes: Int) throws -> ResourceResidencyEstimate {
            try XCTUnwrap(ResourceResidencyEstimate(logicalByteCount: bytes, estimatedByteCount: bytes))
        }
        let previous = try ledger.admit(estimate(20), to: .resident)
        let before = ledger.snapshot
        for requests: [ResourceResidencyBudget.Admission] in [
            [.init(try estimate(40), to: .resident), .init(try estimate(60), to: .staging)],
            [.init(try estimate(60), to: .resident), .init(try estimate(30), to: .staging)],
            Array(repeating: .init(try estimate(1), to: .resident), count: 3),
            []
        ] {
            XCTAssertThrowsError(try ledger.admitBatch(requests))
            XCTAssertEqual(ledger.snapshot, before)
        }
        let result = try ledger.admitBatch([
            .init(try estimate(30), to: .resident), .init(try estimate(40), to: .staging)
        ])
        XCTAssertEqual(ledger.snapshot.resident.estimatedByteCount, 50)
        XCTAssertEqual(ledger.snapshot.staging.estimatedByteCount, 40)
        XCTAssertEqual(ledger.snapshot.peakEstimatedByteCount, 90)
        XCTAssertTrue(ledger.cancel(result[1]))
        XCTAssertFalse(try ledger.transition(result[1], to: .resident, estimate: estimate(40)))
        XCTAssertTrue(ledger.release(result[1]))
        XCTAssertTrue(ledger.release(result[0]))
        XCTAssertTrue(ledger.release(previous))
        XCTAssertEqual(ledger.snapshot.liveLeaseCount, 0)
        XCTAssertEqual(ledger.snapshot.peakEstimatedByteCount, 90)
    }

    func testOverflowAndHardBatchLimitDoNotMutateLedger() throws {
        let limits = try XCTUnwrap(ResourceResidencyBudgetLimits(maximumDecodePeakEstimatedBytes: .max,
            maximumStagingEstimatedBytes: .max, maximumResidentEstimatedBytes: .max,
            maximumInFlightRetirementEstimatedBytes: .max, maximumTotalEstimatedBytes: .max,
            maximumTotalLogicalBytes: .max, maximumLiveLeaseCount: 1024))
        let ledger = ResourceResidencyBudget(limits: limits)
        let huge = try XCTUnwrap(ResourceResidencyEstimate(logicalByteCount: 0, estimatedByteCount: .max))
        let small = try XCTUnwrap(ResourceResidencyEstimate(logicalByteCount: 0, estimatedByteCount: 1))
        let before = ledger.snapshot
        XCTAssertThrowsError(try ledger.admitBatch([.init(huge, to: .resident), .init(small, to: .staging)]))
        XCTAssertThrowsError(try ledger.admitBatch(Array(repeating: .init(small, to: .resident),
            count: ResourceResidencyBudget.maximumAdmissionBatch + 1)))
        XCTAssertEqual(ledger.snapshot, before)
    }
}
