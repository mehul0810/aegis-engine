import AegisCore
import XCTest

final class OptionalWorkOrchestratorTests: XCTestCase {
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
        XCTAssertEqual(blockedPhysics.streamingPressureDecision(from: normal).optionalAdmission,
                       ResourcePressurePolicy.OptionalAdmission.allow(upToEstimatedBytes: 15))

        let atCapacity = try XCTUnwrap(OptionalWorkOrchestrator(maximumPhysicsBodies: 4,
            maximumPhysicsChanges: 1, cpuWarningRatio: 0.8, cpuCriticalRatio: 1))
        let replacement = try XCTUnwrap(atCapacity.plan(pressure: normal, cpuRatio: 0.5,
            activePhysics: 4, physicsAdmissionBytes: 15, streamingAdmissionBytes: 15))
        XCTAssertFalse(replacement.physicsAdmissionGranted,
                       "a body replacement begins with retirement and needs a fresh grant to promote")
        XCTAssertEqual(replacement.physicsMaxChanges, 1)
        XCTAssertEqual(replacement.streamingAdmissionBytes, 15)
    }
}
