import AegisCore
import XCTest

final class OptionalWorkOrchestratorTests: XCTestCase {
    private func makePolicies() throws -> (OptionalWorkOrchestrator.Coordinator, ResourcePressurePolicy, ResourceResidencyBudgetLimits) {
        let limits = try XCTUnwrap(ResourceResidencyBudgetLimits(maximumDecodePeakEstimatedBytes: 100,
            maximumStagingEstimatedBytes: 100, maximumResidentEstimatedBytes: 100,
            maximumInFlightRetirementEstimatedBytes: 100, maximumTotalEstimatedBytes: 100,
            maximumTotalLogicalBytes: 100, maximumLiveLeaseCount: 8))
        let config = try XCTUnwrap(ResourcePressurePolicy.Configuration(budgetLimits: limits,
            engineEstimateThresholds: XCTUnwrap(.init(lowWaterBytes: 20, warningBytes: 60, criticalBytes: 80)),
            maximumOptionalAdmissionEstimatedBytes: 25, maximumResidencyReductionEstimatedBytes: 20,
            minimumRecoverySamples: 2, recoveryCooldownNanoseconds: 0, observesSystemPressure: false))
        let policy = try XCTUnwrap(OptionalWorkOrchestrator(maximumPhysicsBodies: 4,
            maximumPhysicsChanges: 2, cpuWarningRatio: 0.8, cpuCriticalRatio: 1))
        return (.init(policy: policy), ResourcePressurePolicy(configuration: config), limits)
    }

    func testMeasuredWindowAdmissionAndRecovery() throws {
        typealias Coordinator = OptionalWorkOrchestrator.Coordinator
        var (coordinator, memory, limits) = try makePolicies()
        let ledger = ResourceResidencyBudget(limits: limits)
        XCTAssertNil(Coordinator.TimingBudgets(cpu: 1, gpu: 0, storage: 1))
        let budgets = try XCTUnwrap(Coordinator.TimingBudgets(cpu: 10, gpu: 5, storage: 10))
        func sample(_ start: UInt64, cpu: UInt64? = 1, gpu: UInt64? = 1, storage: UInt64? = 1,
                    thermal: Bool? = false, stamp: UInt64? = nil, age: UInt64 = 100,
                    end: UInt64? = nil) throws -> Coordinator.Decision {
            let now = end ?? (start + 60)
            let pressure = memory.evaluate(.init(residency: ledger.snapshot, systemPressure: nil,
                                                 monotonicTimeNanoseconds: stamp ?? now))
            return try XCTUnwrap(coordinator.evaluateMeasured(pressure: pressure, budgets: budgets,
                cpuNanoseconds: cpu, gpuNanoseconds: gpu, storageNanoseconds: storage,
                thermalLimited: thermal, startedAt: start, now: now, maximumAge: age,
                activePhysics: 1, physicsBytes: 10, streamingBytes: 10, currentRank: 1,
                minimumRank: 0, preferredRank: 2, overlapBytes: 64, transitionCooldown: 0))
        }
        let storage = try sample(1, storage: 8)
        XCTAssertEqual(storage.bottleneck, .storage)
        XCTAssertEqual(storage.plan.streamingAdmissionBytes, 0)
        XCTAssertNil(storage.renderOffer)
        XCTAssertEqual(try sample(101, cpu: 9).bottleneck, .cpu)
        XCTAssertEqual(try sample(201, gpu: 60, thermal: true).bottleneck, .thermal)
        let overloaded = try sample(301, cpu: 9, gpu: 60)
        XCTAssertEqual(overloaded.bottleneck, .gpu)
        XCTAssertEqual(overloaded.renderOffer?.toRank, 0)
        XCTAssertNil(try sample(401).renderOffer)
        let recovered = try sample(501)
        XCTAssertTrue(recovered.allowsPhysicsWorkers(atMonotonicTimeNanoseconds: 601))
        XCTAssertFalse(recovered.allowsPhysicsWorkers(atMonotonicTimeNanoseconds: 602))
        let offer = try XCTUnwrap(recovered.renderOffer)
        XCTAssertTrue(coordinator.beginRenderTransition(offer, reservedOverlapBytes: 64, at: 561))
        let overlap = try sample(550, end: 590)
        XCTAssertFalse(coordinator.isRenderTransitionValid(offer))
        XCTAssertNil(coordinator.finishRenderTransition(offer, succeeded: true, at: 591))
        for invalid in [overlap, try sample(701, storage: nil), try sample(801, thermal: nil),
                        try sample(901, gpu: 61), try sample(1001, cpu: 0), try sample(1101, stamp: 1100),
                        try sample(1201, age: 59), try sample(1301, end: 1300), try sample(1401, stamp: 1462)] {
            XCTAssertEqual(invalid.bottleneck, .telemetryUnavailable)
            XCTAssertNil(invalid.renderOffer)
            XCTAssertFalse(invalid.plan.physicsAdmissionGranted)
            XCTAssertEqual(invalid.plan.streamingAdmissionBytes, 0)
        }
        XCTAssertEqual(try sample(1501).plan.streamingAdmissionBytes, 10)
    }

    func testRenderOffersRespectPressureCooldownAndReservation() throws {
        var (coordinator, pressurePolicy, limits) = try makePolicies()
        let normal = pressurePolicy.evaluate(.init(residency: ResourceResidencyBudget(limits: limits).snapshot,
            systemPressure: nil, monotonicTimeNanoseconds: 1))
        func sample(_ time: UInt64, cpu: Double? = 0.2, gpu: Double? = 0.2,
                    preferred: Int = 2, rank: Int = 2, thermal: Bool = false)
            throws -> OptionalWorkOrchestrator.Coordinator.Decision {
            try XCTUnwrap(coordinator.evaluateDetailed(pressure: normal, cpuRatio: cpu,
                gpuRatio: gpu, storageRatio: 0.2, thermalLimited: thermal,
                sampledAt: time, now: time, maximumAge: 100, activePhysics: 2,
                physicsBytes: 10, streamingBytes: 10, currentRank: rank,
                minimumRank: 0, preferredRank: preferred, overlapBytes: 64,
                transitionCooldown: 4))
        }
        let cpuOnly = try sample(1, cpu: 1)
        XCTAssertEqual(cpuOnly.bottleneck, .cpu)
        XCTAssertNil(cpuOnly.renderOffer)
        let overloaded = try sample(2, gpu: 1)
        XCTAssertEqual(overloaded.bottleneck, .gpu)
        let offer = try XCTUnwrap(overloaded.renderOffer)
        XCTAssertEqual(offer.toRank, 1)
        XCTAssertFalse(coordinator.beginRenderTransition(offer, reservedOverlapBytes: 64, at: 1))
        XCTAssertFalse(coordinator.beginRenderTransition(offer, reservedOverlapBytes: 63, at: 2))
        XCTAssertTrue(coordinator.beginRenderTransition(offer, reservedOverlapBytes: 64, at: 2))
        XCTAssertNil(coordinator.finishRenderTransition(offer, succeeded: false, at: 2))
        XCTAssertNil(try sample(3, gpu: 1).renderOffer)
        XCTAssertNil(try sample(4, gpu: nil).renderOffer)
        XCTAssertNil(try sample(5).renderOffer)
        let retry = try XCTUnwrap(sample(6, gpu: 1).renderOffer)
        XCTAssertTrue(coordinator.beginRenderTransition(retry, reservedOverlapBytes: 64, at: 6))
        XCTAssertNil(coordinator.finishRenderTransition(offer, succeeded: false, at: 6))
        XCTAssertNil(coordinator.finishRenderTransition(retry, succeeded: true, at: 5))
        XCTAssertEqual(coordinator.finishRenderTransition(retry, succeeded: true, at: 6), 1)
        XCTAssertNil(try sample(7, rank: 1).renderOffer)
        XCTAssertNil(try sample(8, rank: 1).renderOffer)
        let recovered = try XCTUnwrap(sample(10, rank: 1).renderOffer)
        XCTAssertEqual(recovered.reason, .recovery)
        XCTAssertEqual(recovered.toRank, 2)
        XCTAssertTrue(coordinator.beginRenderTransition(recovered, reservedOverlapBytes: 64, at: 10))
        XCTAssertNil(try sample(11, rank: 1, thermal: true).renderOffer)
        XCTAssertFalse(coordinator.isRenderTransitionValid(recovered))
        XCTAssertNil(coordinator.finishRenderTransition(recovered, succeeded: true, at: 11))
        XCTAssertNil(try sample(12, rank: 1).renderOffer)
        XCTAssertNil(try sample(13, rank: 1).renderOffer)
        let anotherUpgrade = try XCTUnwrap(sample(15, rank: 1).renderOffer)
        XCTAssertTrue(coordinator.beginRenderTransition(anotherUpgrade, reservedOverlapBytes: 64, at: 15))
        XCTAssertNil(try sample(16, gpu: nil, rank: 1).renderOffer)
        XCTAssertFalse(coordinator.isRenderTransitionValid(anotherUpgrade))
        XCTAssertNil(coordinator.finishRenderTransition(anotherUpgrade, succeeded: true, at: 16))
        let manual = try XCTUnwrap(sample(20, cpu: 1, preferred: 0).renderOffer)
        XCTAssertEqual(manual.reason, .manualPreference)
        XCTAssertFalse(coordinator.beginRenderTransition(manual, reservedOverlapBytes: 64, at: 102))
        _ = coordinator.evaluate(pressure: normal, cpuRatio: 0.2, gpuRatio: 0.2,
            storageRatio: 0.2, thermalLimited: false, sampledAt: 21, now: 21,
            maximumAge: 100, activePhysics: 2, physicsBytes: 10, streamingBytes: 10)
        XCTAssertFalse(coordinator.beginRenderTransition(manual, reservedOverlapBytes: 64, at: 21))
        let pending = try XCTUnwrap(sample(22, rank: 1).renderOffer)
        XCTAssertTrue(coordinator.beginRenderTransition(pending, reservedOverlapBytes: 64, at: 22))
        _ = try sample(23, preferred: 1, rank: 1)
        XCTAssertNil(coordinator.finishRenderTransition(pending, succeeded: true, at: 23))
        let delayed = try XCTUnwrap(sample(30, rank: 1).renderOffer)
        XCTAssertTrue(coordinator.beginRenderTransition(delayed, reservedOverlapBytes: 64, at: 30))
        XCTAssertNil(coordinator.finishRenderTransition(delayed, succeeded: true, at: 102))
    }

    func testInvalidOrUnfundedReevaluationRevokesRenderOffers() throws {
        for rank in [1, 2] {
            var (coordinator, memory, limits) = try makePolicies()
            let ledger = ResourceResidencyBudget(limits: limits)
            func sample(_ time: UInt64, _ bytes: UInt64, minimum: Int = 0)
                -> OptionalWorkOrchestrator.Coordinator.Decision? {
                let pressure = memory.evaluate(.init(residency: ledger.snapshot, systemPressure: nil,
                                                     monotonicTimeNanoseconds: time))
                return coordinator.evaluateDetailed(pressure: pressure, cpuRatio: 0.2,
                    gpuRatio: rank == 2 ? 1 : 0.2, storageRatio: 0.2, thermalLimited: false,
                    sampledAt: time, now: time, maximumAge: 20, activePhysics: 1,
                    physicsBytes: 10, streamingBytes: 10, currentRank: rank, minimumRank: minimum,
                    preferredRank: 2, overlapBytes: bytes, transitionCooldown: 2)
            }
            let stale = try XCTUnwrap(sample(1, 64)?.renderOffer)
            XCTAssertNil(sample(2, 0))
            XCTAssertFalse(coordinator.beginRenderTransition(stale, reservedOverlapBytes: 64, at: 2))
            let first = try XCTUnwrap(sample(3, 64)?.renderOffer)
            XCTAssertTrue(coordinator.beginRenderTransition(first, reservedOverlapBytes: 80, at: 3))
            XCTAssertNil(sample(4, 80)?.renderOffer)
            XCTAssertTrue(coordinator.isRenderTransitionValid(first))
            XCTAssertNil(sample(5, 81)?.renderOffer)
            XCTAssertFalse(coordinator.isRenderTransitionValid(first))
            XCTAssertNil(sample(6, 64)?.renderOffer)
            XCTAssertNil(coordinator.finishRenderTransition(first, succeeded: true, at: 6))
            XCTAssertNil(sample(7, 64)?.renderOffer)
            let second = try XCTUnwrap(sample(8, 64)?.renderOffer)
            XCTAssertTrue(coordinator.beginRenderTransition(second, reservedOverlapBytes: 64, at: 8))
            XCTAssertNil(sample(9, 64, minimum: 3))
            XCTAssertNil(coordinator.finishRenderTransition(second, succeeded: true, at: 9))
            let retry = try XCTUnwrap(sample(11, 64)?.renderOffer)
            XCTAssertTrue(coordinator.beginRenderTransition(retry, reservedOverlapBytes: 64, at: 11))
            XCTAssertEqual(coordinator.finishRenderTransition(retry, succeeded: true, at: 11), retry.toRank)
        }
    }

    func testRaisedMinimumCancelsPendingDowngradeUntilAnotherOffer() throws {
        var (coordinator, memory, limits) = try makePolicies()
        let ledger = ResourceResidencyBudget(limits: limits)
        func sample(_ time: UInt64, minimum: Int) throws -> OptionalWorkOrchestrator.Coordinator.Decision {
            let pressure = memory.evaluate(.init(residency: ledger.snapshot, systemPressure: nil,
                                                 monotonicTimeNanoseconds: time))
            return try XCTUnwrap(coordinator.evaluateDetailed(pressure: pressure, cpuRatio: 0.2,
                gpuRatio: 1, storageRatio: 0.2, thermalLimited: false, sampledAt: time, now: time,
                maximumAge: 10, activePhysics: 1, physicsBytes: 10, streamingBytes: 10,
                currentRank: 2, minimumRank: minimum, preferredRank: 2, overlapBytes: 64,
                transitionCooldown: 2))
        }
        let offer = try XCTUnwrap(sample(1, minimum: 1).renderOffer)
        XCTAssertTrue(coordinator.beginRenderTransition(offer, reservedOverlapBytes: 64, at: 1))
        XCTAssertNil(try sample(2, minimum: 2).renderOffer)
        XCTAssertFalse(coordinator.isRenderTransitionValid(offer))
        XCTAssertNil(try sample(3, minimum: 1).renderOffer)
        XCTAssertNil(coordinator.finishRenderTransition(offer, succeeded: true, at: 3))
        XCTAssertNil(try sample(4, minimum: 1).renderOffer)
        let retry = try XCTUnwrap(sample(5, minimum: 1).renderOffer)
        XCTAssertTrue(coordinator.beginRenderTransition(retry, reservedOverlapBytes: 64, at: 5))
        XCTAssertEqual(coordinator.finishRenderTransition(retry, succeeded: true, at: 5), 1)
    }

    func testCoordinatedRecoveryAndExpiry() throws {
        let limits = try XCTUnwrap(ResourceResidencyBudgetLimits(maximumDecodePeakEstimatedBytes: 100,
            maximumStagingEstimatedBytes: 100, maximumResidentEstimatedBytes: 100,
            maximumInFlightRetirementEstimatedBytes: 100, maximumTotalEstimatedBytes: 100,
            maximumTotalLogicalBytes: 100, maximumLiveLeaseCount: 8))
        let config = try XCTUnwrap(ResourcePressurePolicy.Configuration(budgetLimits: limits,
            engineEstimateThresholds: XCTUnwrap(.init(lowWaterBytes: 20, warningBytes: 60, criticalBytes: 80)),
            maximumOptionalAdmissionEstimatedBytes: 25, maximumResidencyReductionEstimatedBytes: 20,
            minimumRecoverySamples: 2, recoveryCooldownNanoseconds: 0, observesSystemPressure: false))
        var policy = ResourcePressurePolicy(configuration: config)
        let budget = ResourceResidencyBudget(limits: limits)
        let normal = policy.evaluate(.init(residency: budget.snapshot, systemPressure: nil, monotonicTimeNanoseconds: 1))
        let orchestrator = try XCTUnwrap(OptionalWorkOrchestrator(maximumPhysicsBodies: 4,
                                                                  maximumPhysicsChanges: 2,
                                                                  cpuWarningRatio: 0.8, cpuCriticalRatio: 1))
        var coordinator = OptionalWorkOrchestrator.Coordinator(policy: orchestrator)
        func sample(_ time: UInt64, gpu: Double? = 0.2, storage: Double? = 0.2,
                    hot: Bool = false) throws -> OptionalWorkOrchestrator.Plan {
            try XCTUnwrap(coordinator.evaluate(pressure: normal, cpuRatio: 0.2,
                gpuRatio: gpu, storageRatio: storage, thermalLimited: hot,
                sampledAt: time, now: time, maximumAge: 10, activePhysics: 2,
                physicsBytes: 10, streamingBytes: 10))
        }
        XCTAssertEqual(try sample(1, gpu: 1).physicsMaxActive, 0)
        XCTAssertEqual(try sample(2).physicsMaxActive, 0)
        XCTAssertEqual(try sample(2).physicsMaxActive, 0)
        XCTAssertEqual(try sample(3).physicsMaxActive, 0)
        let recovered = try sample(4, storage: nil)
        XCTAssertTrue(recovered.physicsAdmissionGranted)
        XCTAssertEqual(recovered.streamingAdmissionBytes, 0)
        XCTAssertFalse(recovered.physicsGrant(atMonotonicTimeNanoseconds: 15).admissionGranted)
        XCTAssertEqual(try sample(5).streamingAdmissionBytes, 10)
        XCTAssertEqual(try sample(6, gpu: nil).streamingAdmissionBytes, 0)
        XCTAssertEqual(try sample(7, hot: true).physicsMaxActive, 0)
        XCTAssertEqual(try sample(8, gpu: nil).physicsMaxActive, 0)
        XCTAssertEqual(try sample(9).physicsMaxActive, 0)
        XCTAssertTrue(try sample(10).physicsAdmissionGranted)
    }

    func testSharedMemoryAndCpuGrants() throws {
        let limits = try XCTUnwrap(ResourceResidencyBudgetLimits(maximumDecodePeakEstimatedBytes: 100,
            maximumStagingEstimatedBytes: 100, maximumResidentEstimatedBytes: 100,
            maximumInFlightRetirementEstimatedBytes: 100, maximumTotalEstimatedBytes: 100,
            maximumTotalLogicalBytes: 100, maximumLiveLeaseCount: 8))
        let config = try XCTUnwrap(ResourcePressurePolicy.Configuration(budgetLimits: limits,
            engineEstimateThresholds: XCTUnwrap(.init(lowWaterBytes: 20, warningBytes: 60, criticalBytes: 80)),
            maximumOptionalAdmissionEstimatedBytes: 25, maximumResidencyReductionEstimatedBytes: 20,
            minimumRecoverySamples: 2, recoveryCooldownNanoseconds: 0, observesSystemPressure: false))
        var policy = ResourcePressurePolicy(configuration: config)
        let budget = ResourceResidencyBudget(limits: limits)
        let normal = policy.evaluate(.init(residency: budget.snapshot, systemPressure: nil, monotonicTimeNanoseconds: 1))
        let orchestrator = try XCTUnwrap(OptionalWorkOrchestrator(maximumPhysicsBodies: 4,
                                                                  maximumPhysicsChanges: 2,
                                                                  cpuWarningRatio: 0.8, cpuCriticalRatio: 1))
        let allowed = try XCTUnwrap(orchestrator.plan(pressure: normal, cpuRatio: 0.5, activePhysics: 0,
                                                       physicsAdmissionBytes: 15, streamingAdmissionBytes: 15))
        XCTAssertEqual(allowed.physicsMaxActive, 1)
        XCTAssertTrue(allowed.physicsAdmissionGranted)
        XCTAssertEqual(allowed.physicsMaxChanges, 1)
        XCTAssertEqual(allowed.streamingAdmissionBytes, 0)
        let missing = try XCTUnwrap(orchestrator.plan(pressure: normal, cpuRatio: nil, activePhysics: 2,
                                                       physicsAdmissionBytes: 15, streamingAdmissionBytes: 10))
        XCTAssertEqual(missing.physicsMaxActive, 2)
        XCTAssertEqual(missing.physicsMaxChanges, 0)
        XCTAssertEqual(missing.streamingAdmissionBytes, 0)
        let overload = try XCTUnwrap(orchestrator.plan(pressure: normal, cpuRatio: 1.1, activePhysics: 2,
                                                        physicsAdmissionBytes: 15, streamingAdmissionBytes: 10))
        XCTAssertEqual(overload.physicsMaxActive, 0)
        XCTAssertEqual(overload.physicsMaxChanges, 2)
        XCTAssertEqual(overload.streamingAdmissionBytes, 0)
        XCTAssertNil(orchestrator.plan(pressure: normal, cpuRatio: .nan, activePhysics: 0,
                                       physicsAdmissionBytes: 1, streamingAdmissionBytes: 1))
    }

    func testImpossiblePhysicsAdmissionDoesNotConsumeStreamingShare() throws {
        let limits = try XCTUnwrap(ResourceResidencyBudgetLimits(maximumDecodePeakEstimatedBytes: 100,
            maximumStagingEstimatedBytes: 100, maximumResidentEstimatedBytes: 100,
            maximumInFlightRetirementEstimatedBytes: 100, maximumTotalEstimatedBytes: 100,
            maximumTotalLogicalBytes: 100, maximumLiveLeaseCount: 8))
        let config = try XCTUnwrap(ResourcePressurePolicy.Configuration(budgetLimits: limits,
            engineEstimateThresholds: XCTUnwrap(.init(lowWaterBytes: 20, warningBytes: 60, criticalBytes: 80)),
            maximumOptionalAdmissionEstimatedBytes: 25, maximumResidencyReductionEstimatedBytes: 20,
            minimumRecoverySamples: 2, recoveryCooldownNanoseconds: 0, observesSystemPressure: false))
        var policy = ResourcePressurePolicy(configuration: config)
        let normal = policy.evaluate(.init(
            residency: ResourceResidencyBudget(limits: limits).snapshot,
            systemPressure: nil, monotonicTimeNanoseconds: 1))

        let noChanges = try XCTUnwrap(OptionalWorkOrchestrator(maximumPhysicsBodies: 4,
            maximumPhysicsChanges: 0, cpuWarningRatio: 0.8, cpuCriticalRatio: 1))
        let blockedPhysics = try XCTUnwrap(noChanges.plan(pressure: normal, cpuRatio: 0.5,
            activePhysics: 0, physicsAdmissionBytes: 15, streamingAdmissionBytes: 15))
        XCTAssertFalse(blockedPhysics.physicsAdmissionGranted)
        XCTAssertEqual(blockedPhysics.physicsMaxChanges, 0)
        XCTAssertEqual(blockedPhysics.streamingAdmissionBytes, 15)
        XCTAssertEqual(blockedPhysics.streamingPressureDecision(atMonotonicTimeNanoseconds: 1).optionalAdmission,
                       ResourcePressurePolicy.OptionalAdmission.allow(upToEstimatedBytes: 15))
        XCTAssertEqual(blockedPhysics.streamingPressureDecision(from: normal).optionalAdmission,
                       .allow(upToEstimatedBytes: 15), "the untimed compatibility API keeps its existing behavior")

        let atCapacity = try XCTUnwrap(OptionalWorkOrchestrator(maximumPhysicsBodies: 4,
            maximumPhysicsChanges: 1, cpuWarningRatio: 0.8, cpuCriticalRatio: 1))
        let replacement = try XCTUnwrap(atCapacity.plan(pressure: normal, cpuRatio: 0.5,
            activePhysics: 4, physicsAdmissionBytes: 15, streamingAdmissionBytes: 15))
        XCTAssertFalse(replacement.physicsAdmissionGranted,
                       "a body replacement begins with retirement and needs a fresh grant to promote")
        XCTAssertEqual(replacement.physicsMaxChanges, 1)
        XCTAssertEqual(replacement.streamingAdmissionBytes, 15)
    }

    func testTimestampedPlanRejectsStaleAndFuturePressureAndCPUSamples() throws {
        let limits = try XCTUnwrap(ResourceResidencyBudgetLimits(maximumDecodePeakEstimatedBytes: 100,
            maximumStagingEstimatedBytes: 100, maximumResidentEstimatedBytes: 100,
            maximumInFlightRetirementEstimatedBytes: 100, maximumTotalEstimatedBytes: 100,
            maximumTotalLogicalBytes: 100, maximumLiveLeaseCount: 8))
        let config = try XCTUnwrap(ResourcePressurePolicy.Configuration(budgetLimits: limits,
            engineEstimateThresholds: XCTUnwrap(.init(lowWaterBytes: 20, warningBytes: 60, criticalBytes: 80)),
            maximumOptionalAdmissionEstimatedBytes: 25, maximumResidencyReductionEstimatedBytes: 20,
            minimumRecoverySamples: 2, recoveryCooldownNanoseconds: 0, observesSystemPressure: false))
        var policy = ResourcePressurePolicy(configuration: config)
        let budget = ResourceResidencyBudget(limits: limits)
        let freshPressure = policy.evaluate(.init(residency: budget.snapshot, systemPressure: nil,
                                                   monotonicTimeNanoseconds: 100))
        let orchestrator = try XCTUnwrap(OptionalWorkOrchestrator(maximumPhysicsBodies: 4,
            maximumPhysicsChanges: 2, cpuWarningRatio: 0.8, cpuCriticalRatio: 1))

        let fresh = try XCTUnwrap(orchestrator.plan(pressure: freshPressure, cpuRatio: 0.5,
            cpuSampledAtMonotonicNanoseconds: 100, atMonotonicTimeNanoseconds: 100,
            maximumSampleAgeNanoseconds: 10, activePhysics: 0,
            physicsAdmissionBytes: 10, streamingAdmissionBytes: 10))
        XCTAssertTrue(fresh.physicsAdmissionGranted, "a sample exactly at the age limit is fresh")
        XCTAssertEqual(fresh.streamingAdmissionBytes, 10)
        XCTAssertTrue(fresh.physicsGrant(atMonotonicTimeNanoseconds: 110).admissionGranted,
                       "a grant remains valid at the inclusive freshness boundary")
        XCTAssertEqual(fresh.physicsGrant(atMonotonicTimeNanoseconds: 110).maxAdmissions, 1)
        XCTAssertFalse(fresh.physicsGrant(atMonotonicTimeNanoseconds: 111).admissionGranted,
                        "a cached plan cannot authorize physics after its samples expire")
        XCTAssertEqual(fresh.physicsGrant(atMonotonicTimeNanoseconds: 111).maxAdmissions, 0,
                       "an expired plan carries an explicit zero-admission cap")
        XCTAssertEqual(fresh.streamingPressureDecision(from: freshPressure).optionalAdmission,
                       .deferAdmission(.telemetryUnavailable),
                       "a timed plan's compatibility API cannot bypass use-time freshness")
        XCTAssertEqual(fresh.physicsGrant(atMonotonicTimeNanoseconds: 111).maxActive, 0,
                       "expiry removes only the body admission from the cached target")
        let expiredStreaming = fresh.streamingPressureDecision(atMonotonicTimeNanoseconds: 111)
        XCTAssertEqual(expiredStreaming.optionalAdmission, .deferAdmission(.telemetryUnavailable),
                       "a cached streaming decision must be revalidated when applied")
        XCTAssertEqual(expiredStreaming.residencyReduction, .none)

        let staleCPU = try XCTUnwrap(orchestrator.plan(pressure: freshPressure, cpuRatio: 0.5,
            cpuSampledAtMonotonicNanoseconds: 89, atMonotonicTimeNanoseconds: 100,
            maximumSampleAgeNanoseconds: 10, activePhysics: 0,
            physicsAdmissionBytes: 10, streamingAdmissionBytes: 10))
        XCTAssertFalse(staleCPU.physicsAdmissionGranted)
        XCTAssertEqual(staleCPU.streamingAdmissionBytes, 0)
        XCTAssertEqual(staleCPU.streamingAdmissionDeferral, .telemetryUnavailable)

        let staleCriticalCPU = try XCTUnwrap(orchestrator.plan(pressure: freshPressure, cpuRatio: 1.2,
            cpuSampledAtMonotonicNanoseconds: 89, atMonotonicTimeNanoseconds: 100,
            maximumSampleAgeNanoseconds: 10, activePhysics: 4,
            physicsAdmissionBytes: 10, streamingAdmissionBytes: 10))
        XCTAssertFalse(staleCriticalCPU.physicsAdmissionGranted)
        XCTAssertEqual(staleCriticalCPU.physicsMaxActive, 0,
                       "an expired high CPU sample continues bounded reduction without new admissions")
        XCTAssertEqual(staleCriticalCPU.streamingAdmissionBytes, 0)

        var stalePolicy = ResourcePressurePolicy(configuration: config)
        let stalePressure = stalePolicy.evaluate(.init(residency: budget.snapshot, systemPressure: nil,
                                                        monotonicTimeNanoseconds: 89))
        let oldPressure = try XCTUnwrap(orchestrator.plan(pressure: stalePressure, cpuRatio: 0.5,
            cpuSampledAtMonotonicNanoseconds: 100, atMonotonicTimeNanoseconds: 100,
            maximumSampleAgeNanoseconds: 10, activePhysics: 0,
            physicsAdmissionBytes: 10, streamingAdmissionBytes: 10))
        XCTAssertFalse(oldPressure.physicsAdmissionGranted)
        XCTAssertEqual(oldPressure.streamingAdmissionBytes, 0)
        XCTAssertEqual(oldPressure.streamingPressureDecision(atMonotonicTimeNanoseconds: 100).optionalAdmission,
                       .deferAdmission(.telemetryUnavailable))

        let warningEstimate = try XCTUnwrap(ResourceResidencyEstimate(logicalByteCount: 60,
                                                                       estimatedByteCount: 60))
        let warningLease = try budget.admit(warningEstimate, to: .resident)
        var futurePolicy = ResourcePressurePolicy(configuration: config)
        let futureWarning = futurePolicy.evaluate(.init(residency: budget.snapshot, systemPressure: nil,
                                                         monotonicTimeNanoseconds: 101))
        let futurePressurePlan = try XCTUnwrap(orchestrator.plan(pressure: futureWarning, cpuRatio: 0.5,
            cpuSampledAtMonotonicNanoseconds: 100, atMonotonicTimeNanoseconds: 100,
            maximumSampleAgeNanoseconds: 10, activePhysics: 4,
            physicsAdmissionBytes: 10, streamingAdmissionBytes: 10))
        XCTAssertEqual(futurePressurePlan.physicsMaxActive, 4,
                       "a future pressure sample must not trigger a downgrade")
        XCTAssertEqual(futurePressurePlan.streamingAdmissionBytes, 0)
        XCTAssertEqual(futurePressurePlan.streamingAdmissionDeferral, .telemetryUnavailable)
        XCTAssertEqual(futurePressurePlan.streamingPressureDecision(atMonotonicTimeNanoseconds: 100).optionalAdmission,
                       .deferAdmission(.telemetryUnavailable))
        XCTAssertEqual(futurePressurePlan.streamingPressureDecision(atMonotonicTimeNanoseconds: 100).residencyReduction, .none,
                       "a future pressure sample cannot evict resident streaming content")
        let futureCompatibilityDecision = futurePressurePlan.streamingPressureDecision(from: futureWarning)
        XCTAssertEqual(futureCompatibilityDecision.priority, .normal)
        XCTAssertEqual(futureCompatibilityDecision.status, .telemetryUnavailable)
        XCTAssertEqual(futureCompatibilityDecision.optionalAdmission, .deferAdmission(.telemetryUnavailable))
        XCTAssertEqual(futureCompatibilityDecision.residencyReduction, .none,
                       "the untimestamped compatibility API cannot forward a future sample's trim request")
        XCTAssertTrue(budget.release(warningLease))

        let futureCPU = try XCTUnwrap(orchestrator.plan(pressure: freshPressure, cpuRatio: 0.5,
            cpuSampledAtMonotonicNanoseconds: 101, atMonotonicTimeNanoseconds: 100,
            maximumSampleAgeNanoseconds: 10, activePhysics: 0,
            physicsAdmissionBytes: 10, streamingAdmissionBytes: 10))
        XCTAssertFalse(futureCPU.physicsAdmissionGranted)
        XCTAssertEqual(futureCPU.streamingAdmissionDeferral, .telemetryUnavailable)
    }

    func testDetailedIncompleteObservationCannotGrantOptionalPhysicsWhilePlainContractCan() throws {
        var (coordinator, memory, limits) = try makePolicies()
        let ledger = ResourceResidencyBudget(limits: limits)
        let pressure = memory.evaluate(.init(residency: ledger.snapshot, systemPressure: nil,
                                             monotonicTimeNanoseconds: 1))
        let missingStorage = try XCTUnwrap(coordinator.evaluateDetailed(pressure: pressure,
            cpuRatio: 0.2, gpuRatio: 0.2, storageRatio: nil, thermalLimited: false,
            sampledAt: 1, now: 1, maximumAge: 10, activePhysics: 1, physicsBytes: 10,
            streamingBytes: 10, currentRank: 1, minimumRank: 0, preferredRank: 2,
            overlapBytes: 64, transitionCooldown: 0))
        XCTAssertEqual(missingStorage.bottleneck, .telemetryUnavailable)
        XCTAssertFalse(missingStorage.plan.physicsAdmissionGranted)
        XCTAssertFalse(missingStorage.plan.allowsSimulationDetail(atMonotonicTimeNanoseconds: 1))
        XCTAssertEqual(missingStorage.plan.streamingAdmissionBytes, 0)
        XCTAssertNil(missingStorage.renderOffer)
        let complete = try XCTUnwrap(coordinator.evaluateDetailed(pressure: pressure,
            cpuRatio: 0.2, gpuRatio: 0.2, storageRatio: 0.2, thermalLimited: false,
            sampledAt: 2, now: 2, maximumAge: 10, activePhysics: 1, physicsBytes: 10,
            streamingBytes: 10, currentRank: 1, minimumRank: 0, preferredRank: 2,
            overlapBytes: 64, transitionCooldown: 0))
        XCTAssertTrue(complete.plan.physicsAdmissionGranted)
    }
}
