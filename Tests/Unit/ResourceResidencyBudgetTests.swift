import AegisCore
import XCTest

final class ResourceResidencyBudgetTests: XCTestCase {
    private func limits(decode: Int = 100, staging: Int = 100, resident: Int = 100,
                        retirement: Int = 100, totalEstimated: Int = 200,
                        totalLogical: Int = 200, maxLeases: Int = 64) throws -> ResourceResidencyBudgetLimits {
        try XCTUnwrap(ResourceResidencyBudgetLimits(
            maximumDecodePeakEstimatedBytes: decode,
            maximumStagingEstimatedBytes: staging,
            maximumResidentEstimatedBytes: resident,
            maximumInFlightRetirementEstimatedBytes: retirement,
            maximumTotalEstimatedBytes: totalEstimated,
            maximumTotalLogicalBytes: totalLogical,
            maximumLiveLeaseCount: maxLeases
        ))
    }

    private func estimate(logical: Int, estimated: Int) throws -> ResourceResidencyEstimate {
        try XCTUnwrap(ResourceResidencyEstimate(logicalByteCount: logical, estimatedByteCount: estimated))
    }

    @MainActor
    func testDrainWaitsForCancelledAndLogicalOnlyLeasesUntilReleased() async throws {
        let ledger = ResourceResidencyBudget(limits: try limits())
        let pending = try ledger.admit(estimate(logical: 10, estimated: 40), to: .staging)
        let logicalOnly = try ledger.admit(estimate(logical: 1, estimated: 0), to: .resident)
        XCTAssertTrue(ledger.cancel(pending))
        let before = ledger.snapshot
        let timedOut = try await ledger.waitForDrain(timeout: .milliseconds(10))
        XCTAssertNil(timedOut)
        XCTAssertEqual(ledger.snapshot, before)
        XCTAssertTrue(ledger.release(pending))
        let immediate = try await ledger.waitForDrain(timeout: .zero)
        XCTAssertNil(immediate)
        let release = Task { @MainActor in ledger.release(logicalOnly) }
        let drained = try await ledger.waitForDrain(timeout: .milliseconds(500))
        let released = await release.value
        XCTAssertTrue(released)
        XCTAssertEqual(drained, ledger.snapshot)
        XCTAssertEqual(drained?.peakEstimatedByteCount, 40)
        XCTAssertEqual(drained?.liveLeaseCount, 0)
        let retry = try ledger.admit(estimate(logical: 1, estimated: 1), to: .resident)
        XCTAssertTrue(ledger.release(retry))
        let done = try await ledger.waitForDrain(timeout: .zero)
        XCTAssertEqual(done, ledger.snapshot)
    }

    func testCancellingDrainDoesNotReleaseAnotherOwnersLease() async throws {
        let ledger = ResourceResidencyBudget(limits: try limits())
        let lease = try ledger.admit(estimate(logical: 5, estimated: 10), to: .inFlightRetirement)
        let wait = Task { try await ledger.waitForDrain(timeout: .seconds(1)) }
        wait.cancel()
        do {
            _ = try await wait.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
        XCTAssertEqual(ledger.snapshot.liveLeaseCount, 1)
        XCTAssertTrue(ledger.release(lease))
    }

    func testBatchRetirementIsAtomicForInvalidLeasesAndCapacityFailure() throws {
        let ledger = ResourceResidencyBudget(limits: try limits(retirement: 90))
        let other = ResourceResidencyBudget(limits: try limits())
        let cost = try estimate(logical: 10, estimated: 40)
        let first = try ledger.admit(cost, to: .resident)
        let second = try ledger.admit(cost, to: .resident)
        let busy = try ledger.admit(cost, to: .inFlightRetirement)
        let foreign = try other.admit(cost, to: .resident)
        let before = ledger.snapshot
        XCTAssertFalse(try ledger.retireResidents([first, foreign]))
        XCTAssertFalse(try ledger.retireResidents([first, first]))
        XCTAssertFalse(try ledger.retireResidents([first, busy]))
        XCTAssertThrowsError(try ledger.retireResidents([first, second])) {
            XCTAssertEqual($0 as? ResourceResidencyBudgetError,
                           .phaseBudgetExceeded(phase: .inFlightRetirement, requiredEstimatedByteCount: 120, limit: 90))
        }
        XCTAssertEqual(ledger.snapshot, before)
        XCTAssertTrue(ledger.release(busy))
        XCTAssertTrue(try ledger.retireResidents([first, second]))
        XCTAssertEqual(ledger.snapshot.currentEstimatedByteCount, 80)
        XCTAssertEqual(ledger.snapshot.inFlightRetirement.logicalByteCount, 20)
        XCTAssertEqual(ledger.snapshot.resident.estimatedByteCount, 0)
        XCTAssertTrue(ledger.release(first))
        XCTAssertTrue(ledger.release(second))
        XCTAssertEqual(ledger.snapshot.liveLeaseCount, 0)
    }

    func testPhaseAndAggregateBudgetsRejectWithoutPartialTransition() throws {
        let budget = ResourceResidencyBudget(limits: try limits(decode: 100, staging: 80, resident: 100,
                                                                totalEstimated: 160))
        let decoding = try budget.admit(estimate(logical: 40, estimated: 70), to: .decodePeak)

        XCTAssertThrowsError(try budget.admit(estimate(logical: 20, estimated: 40), to: .decodePeak)) {
            XCTAssertEqual($0 as? ResourceResidencyBudgetError,
                           .phaseBudgetExceeded(phase: .decodePeak, requiredEstimatedByteCount: 110, limit: 100))
        }
        XCTAssertThrowsError(try budget.transition(decoding, to: .staging,
                                                   estimate: estimate(logical: 35, estimated: 90))) {
            XCTAssertEqual($0 as? ResourceResidencyBudgetError,
                           .phaseBudgetExceeded(phase: .staging, requiredEstimatedByteCount: 90, limit: 80))
        }
        XCTAssertEqual(budget.snapshot.decodePeak.estimatedByteCount, 70)
        XCTAssertEqual(budget.snapshot.staging.estimatedByteCount, 0)

        XCTAssertTrue(try budget.transition(decoding, to: .staging,
                                            estimate: estimate(logical: 30, estimated: 60)))
        let resident = try budget.admit(estimate(logical: 70, estimated: 100), to: .resident)
        XCTAssertThrowsError(try budget.admit(estimate(logical: 1, estimated: 1), to: .decodePeak)) {
            XCTAssertEqual($0 as? ResourceResidencyBudgetError,
                           .totalEstimatedBudgetExceeded(requiredEstimatedByteCount: 161, limit: 160))
        }

        let full = budget.snapshot
        XCTAssertEqual(full.currentLogicalByteCount, 100)
        XCTAssertEqual(full.currentEstimatedByteCount, 160)
        XCTAssertEqual(full.peakEstimatedByteCount, 160)
        XCTAssertEqual(full.staging.estimatedByteCount, 60)
        XCTAssertEqual(full.resident.estimatedByteCount, 100)

        XCTAssertTrue(budget.release(decoding))
        XCTAssertTrue(budget.release(resident))
        XCTAssertEqual(budget.snapshot.currentLogicalByteCount, 0)
        XCTAssertEqual(budget.snapshot.currentEstimatedByteCount, 0)
        XCTAssertEqual(budget.snapshot.peakEstimatedByteCount, 160)
    }

    func testCanceledAdmissionRejectsLateCompletionAndAllowsRetry() throws {
        let budget = ResourceResidencyBudget(limits: try limits(totalEstimated: 12, totalLogical: 10))
        let obsolete = try budget.admit(estimate(logical: 10, estimated: 12), to: .decodePeak)
        XCTAssertTrue(budget.cancel(obsolete))
        XCTAssertFalse(budget.cancel(obsolete))
        XCTAssertFalse(try budget.transition(obsolete, to: .resident,
                                             estimate: estimate(logical: 10, estimated: 12)))
        XCTAssertEqual(budget.snapshot.currentEstimatedByteCount, 12,
                       "canceled work remains charged until its allocation is actually released")
        XCTAssertEqual(budget.snapshot.liveLeaseCount, 1)
        XCTAssertThrowsError(try budget.admit(estimate(logical: 10, estimated: 12), to: .decodePeak)) {
            XCTAssertEqual($0 as? ResourceResidencyBudgetError,
                           .totalEstimatedBudgetExceeded(requiredEstimatedByteCount: 24, limit: 12))
        }
        XCTAssertTrue(budget.release(obsolete), "release represents completion of canceled work")
        XCTAssertEqual(budget.snapshot.currentEstimatedByteCount, 0)

        let retry = try budget.admit(estimate(logical: 10, estimated: 12), to: .decodePeak)
        XCTAssertTrue(try budget.transition(retry, to: .resident,
                                            estimate: estimate(logical: 10, estimated: 12)))
        XCTAssertFalse(budget.cancel(retry), "resident resources must be retired or released")
        XCTAssertEqual(budget.snapshot.resident.estimatedByteCount, 12)
        XCTAssertTrue(try budget.transition(retry, to: .inFlightRetirement,
                                            estimate: estimate(logical: 10, estimated: 12)))
        XCTAssertEqual(budget.snapshot.inFlightRetirement.estimatedByteCount, 12)
        XCTAssertTrue(budget.release(retry))
        XCTAssertEqual(budget.snapshot.currentEstimatedByteCount, 0)
    }

    func testRetiringAndReplacementResidentsAreBothChargedUntilCompletion() throws {
        let budget = ResourceResidencyBudget(limits: try limits(resident: 120, retirement: 70,
                                                                totalEstimated: 120, totalLogical: 120))
        let old = try budget.admit(estimate(logical: 60, estimated: 60), to: .resident)
        XCTAssertTrue(try budget.transition(old, to: .inFlightRetirement,
                                            estimate: estimate(logical: 60, estimated: 60)))
        let replacement = try budget.admit(estimate(logical: 60, estimated: 60), to: .resident)

        XCTAssertThrowsError(try budget.admit(estimate(logical: 1, estimated: 1), to: .resident)) {
            XCTAssertEqual($0 as? ResourceResidencyBudgetError,
                           .totalEstimatedBudgetExceeded(requiredEstimatedByteCount: 121, limit: 120))
        }
        XCTAssertEqual(budget.snapshot.resident.estimatedByteCount, 60)
        XCTAssertEqual(budget.snapshot.inFlightRetirement.estimatedByteCount, 60)
        XCTAssertEqual(budget.snapshot.peakEstimatedByteCount, 120)

        XCTAssertTrue(budget.release(old))
        let next = try budget.admit(estimate(logical: 60, estimated: 60), to: .resident)
        XCTAssertEqual(budget.snapshot.currentEstimatedByteCount, 120)
        XCTAssertTrue(budget.release(replacement))
        XCTAssertTrue(budget.release(next))
        XCTAssertEqual(budget.snapshot.currentLogicalByteCount, 0)
    }

    func testSustainedRetirementPressureRejectsOvercommitAndRecoversAfterCompletion() throws {
        let budget = ResourceResidencyBudget(limits: try limits(resident: 64, retirement: 32,
                                                                totalEstimated: 64, totalLogical: 64,
                                                                maxLeases: 3))
        let resource = try estimate(logical: 32, estimated: 32)
        let excess = try estimate(logical: 1, estimated: 1)

        for cycle in 0..<512 {
            let retiring = try budget.admit(resource, to: .resident)
            XCTAssertTrue(try budget.transition(retiring, to: .inFlightRetirement, estimate: resource),
                          "Failed to retire resource in cycle \(cycle)")
            let replacement = try budget.admit(resource, to: .resident)

            let pressured = budget.snapshot
            XCTAssertEqual(pressured.resident.estimatedByteCount, 32)
            XCTAssertEqual(pressured.inFlightRetirement.estimatedByteCount, 32)
            XCTAssertEqual(pressured.currentEstimatedByteCount, 64)
            XCTAssertThrowsError(try budget.admit(excess, to: .resident)) {
                XCTAssertEqual($0 as? ResourceResidencyBudgetError,
                               .totalEstimatedBudgetExceeded(requiredEstimatedByteCount: 65, limit: 64))
            }
            XCTAssertEqual(budget.snapshot.currentEstimatedByteCount, pressured.currentEstimatedByteCount,
                           "Rejected admission changed usage in cycle \(cycle)")
            XCTAssertEqual(budget.snapshot.liveLeaseCount, 2)

            XCTAssertTrue(budget.release(retiring), "Completion did not release retirement in cycle \(cycle)")
            XCTAssertFalse(budget.release(retiring), "A stale lease released twice in cycle \(cycle)")
            let recovered = try budget.admit(resource, to: .resident)
            XCTAssertEqual(budget.snapshot.currentEstimatedByteCount, 64)
            XCTAssertEqual(budget.snapshot.inFlightRetirement.estimatedByteCount, 0)

            XCTAssertTrue(budget.release(replacement))
            XCTAssertTrue(budget.release(recovered))
            XCTAssertEqual(budget.snapshot.currentEstimatedByteCount, 0,
                           "Lease remained after cleanup in cycle \(cycle)")
            XCTAssertEqual(budget.snapshot.currentLogicalByteCount, 0)
            XCTAssertEqual(budget.snapshot.liveLeaseCount, 0)
        }

        XCTAssertEqual(budget.snapshot.peakEstimatedByteCount, 64)
        XCTAssertEqual(budget.snapshot.peakLiveLeaseCount, 2)
    }

    func testTransitionChecksDestinationUsageAndPreservesSourceOnRejection() throws {
        let budget = ResourceResidencyBudget(limits: try limits(resident: 100, retirement: 100,
                                                                totalEstimated: 200, totalLogical: 200))
        let alreadyRetiring = try budget.admit(estimate(logical: 50, estimated: 50), to: .inFlightRetirement)
        let stillResident = try budget.admit(estimate(logical: 60, estimated: 60), to: .resident)

        XCTAssertThrowsError(try budget.transition(stillResident, to: .inFlightRetirement,
                                                   estimate: estimate(logical: 60, estimated: 60))) {
            XCTAssertEqual($0 as? ResourceResidencyBudgetError,
                           .phaseBudgetExceeded(phase: .inFlightRetirement,
                                                requiredEstimatedByteCount: 110, limit: 100))
        }
        XCTAssertEqual(budget.snapshot.resident.estimatedByteCount, 60)
        XCTAssertEqual(budget.snapshot.inFlightRetirement.estimatedByteCount, 50)
        XCTAssertEqual(budget.snapshot.currentEstimatedByteCount, 110)

        XCTAssertTrue(try budget.transition(stillResident, to: .inFlightRetirement,
                                            estimate: estimate(logical: 40, estimated: 40)))
        XCTAssertEqual(budget.snapshot.resident.estimatedByteCount, 0)
        XCTAssertEqual(budget.snapshot.inFlightRetirement.estimatedByteCount, 90)
        XCTAssertTrue(budget.release(alreadyRetiring))
        XCTAssertTrue(budget.release(stillResident))
    }

    func testTransitionRejectsDestinationOverflowWithoutChangingEitherPhase() throws {
        let budget = ResourceResidencyBudget(limits: try limits(decode: .max, staging: .max,
                                                                resident: .max, retirement: .max,
                                                                totalEstimated: .max, totalLogical: .max))
        let destination = try budget.admit(estimate(logical: 1, estimated: .max - 2), to: .inFlightRetirement)
        let source = try budget.admit(estimate(logical: 1, estimated: 1), to: .resident)

        XCTAssertThrowsError(try budget.transition(source, to: .inFlightRetirement,
                                                   estimate: estimate(logical: 1, estimated: 5))) {
            XCTAssertEqual($0 as? ResourceResidencyBudgetError, .counterOverflow)
        }
        XCTAssertEqual(budget.snapshot.inFlightRetirement.estimatedByteCount, .max - 2)
        XCTAssertEqual(budget.snapshot.resident.estimatedByteCount, 1)
        XCTAssertTrue(budget.release(destination))
        XCTAssertTrue(budget.release(source))
    }

    func testMeasuredCountersRemainSeparateFromLogicalAndEstimatedUsage() throws {
        let budget = ResourceResidencyBudget(limits: try limits())
        let lease = try budget.admit(estimate(logical: 10, estimated: 20), to: .resident)
        budget.record(.init(source: .processPhysicalFootprint, byteCount: 200))
        budget.record(.init(source: .metalDeviceAllocation, byteCount: 120))
        let first = budget.snapshot
        XCTAssertEqual(first.currentLogicalByteCount, 10)
        XCTAssertEqual(first.currentEstimatedByteCount, 20)
        XCTAssertEqual(first.processPhysicalFootprintBytes, 200)
        XCTAssertEqual(first.metalDeviceAllocationBytes, 120)

        budget.record(.init(source: .processPhysicalFootprint, byteCount: 180))
        budget.record(.init(source: .metalDeviceAllocation, byteCount: 100))
        let lower = budget.snapshot
        XCTAssertEqual(lower.processPhysicalFootprintBytes, 180)
        XCTAssertEqual(lower.peakProcessPhysicalFootprintBytes, 200)
        XCTAssertEqual(lower.metalDeviceAllocationBytes, 100)
        XCTAssertEqual(lower.peakMetalDeviceAllocationBytes, 120)
        XCTAssertEqual(lower.currentEstimatedByteCount, 20)
        XCTAssertTrue(budget.release(lease))
    }

    func testLeaseTeardownReleasesAndWrongBudgetCannotMutateCharge() throws {
        let limits = try limits()
        let budget = ResourceResidencyBudget(limits: limits)
        let otherBudget = ResourceResidencyBudget(limits: limits)
        var lease: ResourceResidencyLease? = try budget.admit(estimate(logical: 8, estimated: 16), to: .staging)
        XCTAssertFalse(otherBudget.release(try XCTUnwrap(lease)))
        XCTAssertEqual(budget.snapshot.currentEstimatedByteCount, 16)
        lease = nil
        XCTAssertEqual(budget.snapshot.currentEstimatedByteCount, 0)
        XCTAssertEqual(budget.snapshot.staging.peakEstimatedByteCount, 16)
    }

    func testNegativeLimitsAndEmptyEstimatesAreRejected() {
        XCTAssertNil(ResourceResidencyBudgetLimits(maximumDecodePeakEstimatedBytes: -1,
                                                  maximumStagingEstimatedBytes: 0,
                                                  maximumResidentEstimatedBytes: 0,
                                                  maximumInFlightRetirementEstimatedBytes: 0,
                                                  maximumTotalEstimatedBytes: 0,
                                                  maximumTotalLogicalBytes: 0,
                                                  maximumLiveLeaseCount: 1))
        XCTAssertNil(ResourceResidencyEstimate(logicalByteCount: 0, estimatedByteCount: 0))
        XCTAssertNil(ResourceResidencyEstimate(logicalByteCount: -1, estimatedByteCount: 1))
        XCTAssertNil(ResourceResidencyEstimate(logicalByteCount: 1, estimatedByteCount: -1))
        XCTAssertNil(ResourceResidencyBudgetLimits(maximumDecodePeakEstimatedBytes: 0,
                                                  maximumStagingEstimatedBytes: 0,
                                                  maximumResidentEstimatedBytes: 0,
                                                  maximumInFlightRetirementEstimatedBytes: 0,
                                                  maximumTotalEstimatedBytes: 0,
                                                  maximumTotalLogicalBytes: 0,
                                                  maximumLiveLeaseCount:
                                                    ResourceResidencyBudgetLimits.maximumSupportedLiveLeaseCount + 1))
    }

    func testLogicalLimitIsIndependentOfEstimatedAllocationLimit() throws {
        let budget = ResourceResidencyBudget(limits: try limits(decode: 100, totalEstimated: 100,
                                                                totalLogical: 10))
        XCTAssertThrowsError(try budget.admit(estimate(logical: 11, estimated: 1), to: .resident)) {
            XCTAssertEqual($0 as? ResourceResidencyBudgetError,
                           .logicalBudgetExceeded(requiredLogicalByteCount: 11, limit: 10))
        }
        XCTAssertEqual(budget.snapshot.currentEstimatedByteCount, 0)
        let withinLogicalLimit = try budget.admit(estimate(logical: 10, estimated: 1), to: .resident)
        XCTAssertEqual(budget.snapshot.currentLogicalByteCount, 10)
        XCTAssertEqual(budget.snapshot.currentEstimatedByteCount, 1)
        XCTAssertTrue(budget.release(withinLogicalLimit))
    }

    func testCounterOverflowIsRejectedBeforeChangingUsage() throws {
        let budget = ResourceResidencyBudget(limits: try limits(decode: .max, staging: .max,
                                                                resident: .max, retirement: .max,
                                                                totalEstimated: .max, totalLogical: .max))
        let first = try budget.admit(estimate(logical: .max, estimated: .max), to: .decodePeak)
        XCTAssertThrowsError(try budget.admit(estimate(logical: 1, estimated: 1), to: .decodePeak)) {
            XCTAssertEqual($0 as? ResourceResidencyBudgetError, .counterOverflow)
        }
        XCTAssertEqual(budget.snapshot.currentLogicalByteCount, .max)
        XCTAssertEqual(budget.snapshot.currentEstimatedByteCount, .max)
        XCTAssertTrue(budget.release(first))
    }

    func testLiveLeaseCountBoundsBookkeepingEvenForZeroEstimatedBytes() throws {
        let budget = ResourceResidencyBudget(limits: try limits(decode: 0, staging: 0, resident: 0,
                                                                retirement: 0, totalEstimated: 0,
                                                                totalLogical: 2, maxLeases: 2))
        let one = try budget.admit(estimate(logical: 1, estimated: 0), to: .resident)
        let two = try budget.admit(estimate(logical: 1, estimated: 0), to: .resident)
        XCTAssertThrowsError(try budget.admit(estimate(logical: 1, estimated: 0), to: .resident)) {
            XCTAssertEqual($0 as? ResourceResidencyBudgetError, .leaseCountBudgetExceeded(limit: 2))
        }
        XCTAssertEqual(budget.snapshot.liveLeaseCount, 2)
        XCTAssertEqual(budget.snapshot.peakLiveLeaseCount, 2)
        XCTAssertTrue(budget.release(one))
        let replacement = try budget.admit(estimate(logical: 1, estimated: 0), to: .resident)
        XCTAssertEqual(budget.snapshot.liveLeaseCount, 2)
        XCTAssertEqual(budget.snapshot.peakLiveLeaseCount, 2)
        XCTAssertTrue(budget.release(two))
        XCTAssertTrue(budget.release(replacement))
    }
}
