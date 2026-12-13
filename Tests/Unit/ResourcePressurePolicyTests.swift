import AegisCore
import XCTest

final class ResourcePressurePolicyTests: XCTestCase {
    private typealias Policy = ResourcePressurePolicy

    private func limits(totalEstimated: Int = 100, resident: Int = 100) throws -> ResourceResidencyBudgetLimits {
        try XCTUnwrap(ResourceResidencyBudgetLimits(
            maximumDecodePeakEstimatedBytes: totalEstimated,
            maximumStagingEstimatedBytes: totalEstimated,
            maximumResidentEstimatedBytes: resident,
            maximumInFlightRetirementEstimatedBytes: totalEstimated,
            maximumTotalEstimatedBytes: totalEstimated,
            maximumTotalLogicalBytes: totalEstimated,
            maximumLiveLeaseCount: 32
        ))
    }

    private func thresholds(low: UInt64 = 20, warning: UInt64 = 60, critical: UInt64 = 80) throws
        -> Policy.ByteThresholds {
        try XCTUnwrap(Policy.ByteThresholds(lowWaterBytes: low, warningBytes: warning, criticalBytes: critical))
    }

    private func makePolicy(recoverySamples: UInt32 = 2, cooldown: UInt64 = 0,
                            processThresholds: Policy.ByteThresholds? = .init(lowWaterBytes: 40,
                                                                              warningBytes: 70,
                                                                              criticalBytes: 90),
                            metalThresholds: Policy.ByteThresholds? = .init(lowWaterBytes: 10,
                                                                            warningBytes: 50,
                                                                            criticalBytes: 75),
                        observesSystemPressure: Bool = true,
                        maxOptionalAdmission: UInt64 = 25,
                        maxResidencyReduction: UInt64 = 20) throws -> Policy {
        let configuration = try XCTUnwrap(Policy.Configuration(
            budgetLimits: limits(),
            engineEstimateThresholds: thresholds(),
            maximumOptionalAdmissionEstimatedBytes: maxOptionalAdmission,
            maximumResidencyReductionEstimatedBytes: maxResidencyReduction,
            minimumRecoverySamples: recoverySamples,
            recoveryCooldownNanoseconds: cooldown,
            processFootprintThresholds: processThresholds,
            metalAllocationThresholds: metalThresholds,
            observesSystemPressure: observesSystemPressure
        ))
        return Policy(configuration: configuration)
    }

    private func telemetry(estimated: Int = 0, resident: Int = 0,
                           processFootprint: UInt64? = 0, metalAllocation: UInt64? = 0,
                           systemPressure: Policy.SystemPressure? = .normal,
                           time: UInt64) throws -> Policy.Telemetry {
        let budget = ResourceResidencyBudget(limits: try limits())
        var leases: [ResourceResidencyLease] = []
        if resident > 0 {
            leases.append(try budget.admit(try XCTUnwrap(ResourceResidencyEstimate(logicalByteCount: resident,
                                                                                    estimatedByteCount: resident)),
                                           to: .resident))
        }
        if estimated > resident {
            leases.append(try budget.admit(try XCTUnwrap(ResourceResidencyEstimate(logicalByteCount: estimated - resident,
                                                                                    estimatedByteCount: estimated - resident)),
                                           to: .staging))
        }
        if let processFootprint {
            budget.record(.init(source: .processPhysicalFootprint, byteCount: processFootprint))
        }
        if let metalAllocation {
            budget.record(.init(source: .metalDeviceAllocation, byteCount: metalAllocation))
        }
        let snapshot = withExtendedLifetime(leases) { budget.snapshot }
        return .init(residency: snapshot, systemPressure: systemPressure,
                     monotonicTimeNanoseconds: time)
    }

    func testOneAllowanceAcrossCompetingOwnersAndMissingTelemetry() throws {
        let owners: [Policy.OptionalDemand] = [
            .init(admissionBytes: 15, reductionBytes: 15), .init(admissionBytes: .max, reductionBytes: .max),
            .init(admissionBytes: 11, reductionBytes: 11), .init(admissionBytes: 10, reductionBytes: 10),
            .init(admissionBytes: 1, reductionBytes: 9)
        ]
        var policy = try makePolicy()
        let ordinary = try policy.evaluate(telemetry(time: 1))
        let grants = try XCTUnwrap(ordinary.partition(for: owners))
        XCTAssertEqual(grants.map(\.optionalAdmission), [
            .allow(upToEstimatedBytes: 15), .deferAdmission(.budgetExhausted),
            .deferAdmission(.budgetExhausted), .allow(upToEstimatedBytes: 10), .deferAdmission(.budgetExhausted)])
        XCTAssertEqual(ordinary.partition(for: []), [])
        XCTAssertNil(ordinary.partition(for: Array(repeating: .init(), count: Policy.Decision.maximumOwners + 1)))
        let critical = try policy.evaluate(telemetry(estimated: 80, resident: 80, time: 2))
        let trims = try XCTUnwrap(critical.partition(for: owners))
        XCTAssertEqual(trims.map(\.residencyReduction), [.none, .none, .none, .request(upToEstimatedBytes: 10),
                                                      .request(upToEstimatedBytes: 9)])
        XCTAssertTrue(trims.allSatisfy { $0.priority == .critical && $0.activeSignals == .engineEstimate })
        let missing = try policy.evaluate(telemetry(processFootprint: nil, time: 3))
        XCTAssertEqual(missing.partition(for: owners), Array(repeating: missing, count: owners.count))
        let recovering = try policy.evaluate(telemetry(time: 4))
        XCTAssertEqual(recovering.partition(for: owners), Array(repeating: recovering, count: owners.count))
        XCTAssertEqual(try policy.evaluate(telemetry(time: 5)).partition(for: owners)?.map(\.optionalAdmission),
                       grants.map(\.optionalAdmission))
    }

    func testWarningAndCriticalPressureOnlyRecommendOptionalActions() throws {
        var policy = try makePolicy()

        let warning = try policy.evaluate(telemetry(estimated: 60, resident: 60, processFootprint: 20,
                                                    metalAllocation: 20, time: 1))
        XCTAssertEqual(warning.priority, .warning)
        XCTAssertEqual(warning.observedPriority, .warning)
        XCTAssertEqual(warning.activeSignals, [.engineEstimate])
        XCTAssertEqual(warning.optionalAdmission, .deferAdmission(.warningPressure))
        XCTAssertEqual(warning.residencyReduction, .request(upToEstimatedBytes: 20))

        let critical = try policy.evaluate(telemetry(estimated: 80, resident: 70, processFootprint: 20,
                                                     metalAllocation: 20, systemPressure: .critical, time: 2))
        XCTAssertEqual(critical.priority, .critical)
        XCTAssertEqual(critical.observedPriority, .critical)
        XCTAssertTrue(critical.activeSignals.contains(.engineEstimate))
        XCTAssertTrue(critical.activeSignals.contains(.systemPressure))
        XCTAssertEqual(critical.optionalAdmission, .deferAdmission(.criticalPressure))
        XCTAssertEqual(critical.residencyReduction, .request(upToEstimatedBytes: 20))
    }

    func testRecoveryRequiresLowWaterSamplesAndCooldown() throws {
        var policy = try makePolicy(recoverySamples: 2, cooldown: 20)
        let critical = try telemetry(estimated: 80, resident: 80, processFootprint: 95,
                                     metalAllocation: 80, systemPressure: .critical, time: 100)
        XCTAssertEqual(policy.evaluate(critical).priority, .critical)

        let firstLowWater = try telemetry(estimated: 10, resident: 10, processFootprint: 10,
                                           metalAllocation: 5, systemPressure: .normal, time: 110)
        let first = policy.evaluate(firstLowWater)
        XCTAssertEqual(first.priority, .critical)
        XCTAssertEqual(first.status, .recoveryPending)
        XCTAssertEqual(first.recoverySamples, 1)

        let beforeCooldown = try telemetry(estimated: 10, resident: 10, processFootprint: 10,
                                           metalAllocation: 5, systemPressure: .normal, time: 119)
        XCTAssertEqual(policy.evaluate(beforeCooldown).priority, .critical)

        let afterCooldown = try telemetry(estimated: 10, resident: 10, processFootprint: 10,
                                          metalAllocation: 5, systemPressure: .normal, time: 120)
        let recovered = policy.evaluate(afterCooldown)
        XCTAssertEqual(recovered.priority, .normal)
        XCTAssertEqual(recovered.status, .withinBudget)
        XCTAssertEqual(recovered.recoverySamples, 0)
        XCTAssertEqual(recovered.optionalAdmission, .allow(upToEstimatedBytes: 25))
    }

    func testDuplicateAndRegressedSamplesDoNotCountTowardRecovery() throws {
        var policy = try makePolicy(recoverySamples: 2)
        XCTAssertEqual(policy.evaluate(try telemetry(estimated: 80, processFootprint: 95,
                                                     metalAllocation: 80, systemPressure: .critical,
                                                     time: 10)).priority, .critical)

        let firstLowWater = policy.evaluate(try telemetry(estimated: 10, processFootprint: 10,
                                                           metalAllocation: 5, time: 11))
        XCTAssertEqual(firstLowWater.priority, .critical)
        XCTAssertEqual(firstLowWater.recoverySamples, 1)

        let duplicate = policy.evaluate(try telemetry(estimated: 10, processFootprint: 10,
                                                       metalAllocation: 5, time: 11))
        XCTAssertEqual(duplicate.priority, .critical)
        XCTAssertEqual(duplicate.recoverySamples, 1,
                       "an equal timestamp is not a new recovery sample")

        let regressed = policy.evaluate(try telemetry(estimated: 10, processFootprint: 10,
                                                       metalAllocation: 5, time: 9))
        XCTAssertEqual(regressed.priority, .critical)
        XCTAssertEqual(regressed.recoverySamples, 1,
                       "an out-of-order timestamp is not a new recovery sample")

        let secondFreshLowWater = policy.evaluate(try telemetry(estimated: 10, processFootprint: 10,
                                                                 metalAllocation: 5, time: 12))
        XCTAssertEqual(secondFreshLowWater.priority, .normal)
        XCTAssertEqual(secondFreshLowWater.recoverySamples, 0)
    }

    func testStaleCriticalPressureEscalatesWithoutMovingCooldownBack() throws {
        var policy = try makePolicy(recoverySamples: 1, cooldown: 20)
        XCTAssertEqual(policy.evaluate(try telemetry(estimated: 60, time: 100)).priority, .warning)

        let staleCritical = policy.evaluate(try telemetry(estimated: 80, systemPressure: .critical,
                                                           time: 90))
        XCTAssertEqual(staleCritical.priority, .critical,
                       "critical pressure must escalate even when its timestamp regresses")

        let beforeCooldown = policy.evaluate(try telemetry(estimated: 10, processFootprint: 10,
                                                           metalAllocation: 5, time: 119))
        XCTAssertEqual(beforeCooldown.priority, .critical,
                       "a stale escalation timestamp must not shorten the cooldown")

        let atCooldown = policy.evaluate(try telemetry(estimated: 10, processFootprint: 10,
                                                       metalAllocation: 5, time: 120))
        XCTAssertEqual(atCooldown.priority, .normal)
    }

    func testMissingTelemetryDefersAdmissionsAndDoesNotRequestEviction() throws {
        var policy = try makePolicy()
        let missing = policy.evaluate(.init(residency: nil, systemPressure: nil,
                                            monotonicTimeNanoseconds: 1))
        XCTAssertEqual(missing.priority, .warning)
        XCTAssertEqual(missing.status, .telemetryUnavailable)
        XCTAssertTrue(missing.missingSignals.contains(.engineEstimate))
        XCTAssertTrue(missing.missingSignals.contains(.processFootprint))
        XCTAssertTrue(missing.missingSignals.contains(.metalAllocation))
        XCTAssertTrue(missing.missingSignals.contains(.systemPressure))
        XCTAssertEqual(missing.optionalAdmission, .deferAdmission(.telemetryUnavailable))
        XCTAssertEqual(missing.residencyReduction, .none)

        let systemCritical = policy.evaluate(.init(residency: nil, systemPressure: .critical,
                                                   monotonicTimeNanoseconds: 2))
        XCTAssertEqual(systemCritical.priority, .critical,
                       "available critical telemetry must still escalate when another source is missing")
        XCTAssertTrue(systemCritical.activeSignals.contains(.systemPressure))
        XCTAssertTrue(systemCritical.missingSignals.contains(.engineEstimate))
        XCTAssertEqual(systemCritical.optionalAdmission, .deferAdmission(.criticalPressure))
        XCTAssertEqual(systemCritical.residencyReduction, .none)

        var partialPolicy = try makePolicy()
        let partial = try telemetry(estimated: 10, resident: 10, processFootprint: nil,
                                    metalAllocation: 5, systemPressure: .normal, time: 2)
        let incomplete = partialPolicy.evaluate(partial)
        XCTAssertEqual(incomplete.priority, .warning)
        XCTAssertTrue(incomplete.missingSignals.contains(.processFootprint))
        XCTAssertEqual(incomplete.optionalAdmission, .deferAdmission(.telemetryUnavailable))
    }

    func testOwnerAdmissionLimitPreservesIndependentReductionRequest() throws {
        var policy = try makePolicy()
        let allowed = policy.evaluate(try telemetry(estimated: 10, resident: 10,
            processFootprint: 10, metalAllocation: 5, systemPressure: .normal, time: 1))
        let residentOnly = allowed.limitingOptionalAdmission(to: 0, whenEmpty: .disabledByPolicy)
        XCTAssertEqual(residentOnly.optionalAdmission, .deferAdmission(.disabledByPolicy))
        XCTAssertEqual(residentOnly.residencyReduction, allowed.residencyReduction)
        XCTAssertEqual(residentOnly.priority, allowed.priority)

        let bounded = allowed.limitingOptionalAdmission(to: 8)
        XCTAssertEqual(bounded.optionalAdmission, .allow(upToEstimatedBytes: 8))
        XCTAssertEqual(bounded.residencyReduction, allowed.residencyReduction)

        let critical = policy.evaluate(try telemetry(estimated: 80, resident: 80,
            processFootprint: 95, metalAllocation: 80, systemPressure: .critical, time: 2))
        XCTAssertEqual(critical.limitingOptionalAdmission(to: 50).optionalAdmission,
                       critical.optionalAdmission,
                       "an owner limit must not widen a pressure policy deferral")
        XCTAssertEqual(critical.residencyReduction, .request(upToEstimatedBytes: 20))
        XCTAssertEqual(critical.limitingOptionalAdmission(to: 50).residencyReduction,
                       .request(upToEstimatedBytes: 20),
                       "an owner admission limit must preserve an independent pressure trim request")
    }

    func testDecisionFreshnessUsesInclusiveMonotonicAgeAndPreservesPressureActions() throws {
        var normalPolicy = try makePolicy()
        let normal = normalPolicy.evaluate(try telemetry(time: 100))
        XCTAssertEqual(normal.sampledAtMonotonicNanoseconds, 100)
        XCTAssertTrue(normal.isFresh(at: 120, maximumAgeNanoseconds: 20))
        XCTAssertFalse(normal.isFresh(at: 121, maximumAgeNanoseconds: 20))
        XCTAssertFalse(normal.isFresh(at: 99, maximumAgeNanoseconds: 20))

        let expiredNormal = normal.rejectingStaleTelemetry(at: 121, maximumAgeNanoseconds: 20)
        XCTAssertEqual(expiredNormal.status, .telemetryUnavailable)
        XCTAssertEqual(expiredNormal.priority, .normal)
        XCTAssertEqual(expiredNormal.optionalAdmission, .deferAdmission(.telemetryUnavailable))
        XCTAssertEqual(expiredNormal.residencyReduction, .none)

        var warningPolicy = try makePolicy()
        let warning = try warningPolicy.evaluate(telemetry(estimated: 60, resident: 60, time: 100))
        let expiredWarning = warning.rejectingStaleTelemetry(at: 121, maximumAgeNanoseconds: 20)
        XCTAssertEqual(expiredWarning.status, .telemetryUnavailable)
        XCTAssertEqual(expiredWarning.priority, .warning)
        XCTAssertEqual(expiredWarning.optionalAdmission, .deferAdmission(.telemetryUnavailable))
        XCTAssertEqual(expiredWarning.residencyReduction, .request(upToEstimatedBytes: 20))

        let futureWarning = warning.rejectingStaleTelemetry(at: 99, maximumAgeNanoseconds: 20)
        XCTAssertEqual(futureWarning.status, .telemetryUnavailable)
        XCTAssertEqual(futureWarning.priority, .normal,
                       "a future-dated pressure level must not trigger a downgrade")
        XCTAssertEqual(futureWarning.optionalAdmission, .deferAdmission(.telemetryUnavailable))
        XCTAssertEqual(futureWarning.residencyReduction, .none)
    }

    func testRapidPressureChangesEscalateImmediatelyAndResetRecovery() throws {
        var policy = try makePolicy(recoverySamples: 2, cooldown: 10)

        XCTAssertEqual(policy.evaluate(try telemetry(time: 0)).priority, .normal)
        XCTAssertEqual(policy.evaluate(try telemetry(estimated: 60, time: 1)).priority, .warning)
        XCTAssertEqual(policy.evaluate(try telemetry(estimated: 10, time: 5)).recoverySamples, 1)

        let renewedWarning = policy.evaluate(try telemetry(estimated: 60, time: 6))
        XCTAssertEqual(renewedWarning.priority, .warning)
        XCTAssertEqual(renewedWarning.recoverySamples, 0)

        let missing = policy.evaluate(try telemetry(estimated: 10, processFootprint: nil, time: 7))
        XCTAssertEqual(missing.priority, .warning)
        XCTAssertEqual(missing.recoverySamples, 0)

        XCTAssertEqual(policy.evaluate(try telemetry(estimated: 10, time: 8)).recoverySamples, 1)
        let recovered = policy.evaluate(try telemetry(estimated: 10, time: 11))
        XCTAssertEqual(recovered.priority, .normal)
        XCTAssertEqual(recovered.status, .withinBudget)
    }

    func testDistinctCountersAreNotAddedAndAdviceStaysWithinConfiguredBounds() throws {
        var policy = try makePolicy(processThresholds: try thresholds(low: 40, warning: 70, critical: 90),
                                    metalThresholds: try thresholds(low: 10, warning: 50, critical: 75))
        let belowEachThreshold = try policy.evaluate(telemetry(estimated: 30, resident: 30,
                                                               processFootprint: 60, metalAllocation: 40,
                                                               time: 1))
        XCTAssertEqual(belowEachThreshold.priority, .normal,
                       "separate estimates and aggregate readings must not be summed")
        XCTAssertEqual(belowEachThreshold.optionalAdmission, .allow(upToEstimatedBytes: 25))

        let pressure = try policy.evaluate(telemetry(estimated: 70, resident: 70,
                                                     processFootprint: 10, metalAllocation: 10,
                                                     time: 2))
        XCTAssertEqual(pressure.residencyReduction, .request(upToEstimatedBytes: 20))
        XCTAssertEqual(pressure.optionalAdmission, .deferAdmission(.warningPressure))

        var disabledPolicy = try makePolicy(maxOptionalAdmission: 0)
        let disabled = try disabledPolicy.evaluate(telemetry(time: 1))
        XCTAssertEqual(disabled.optionalAdmission, .deferAdmission(.disabledByPolicy))
    }

    func testThresholdsCannotExceedTheConfiguredEngineBudget() throws {
        let overBudgetThresholds = try thresholds(low: 20, warning: 80, critical: 101)
        XCTAssertNil(Policy.Configuration(
            budgetLimits: try limits(),
            engineEstimateThresholds: overBudgetThresholds,
            maximumOptionalAdmissionEstimatedBytes: 10,
            maximumResidencyReductionEstimatedBytes: 10,
            minimumRecoverySamples: 1,
            recoveryCooldownNanoseconds: 0,
            observesSystemPressure: false
        ))
    }
}
