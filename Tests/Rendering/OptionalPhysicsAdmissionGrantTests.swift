import AegisCore
import AegisPhysics
import XCTest

final class OptionalPhysicsAdmissionGrantTests: XCTestCase {
    func testExpiredAndAtCapacityPlansCannotPromoteAfterActiveCountChanges() throws {
        let world = try PhysicsWorld(maxBodies: 8, gravity: .zero)
        let lod = try OptionalPhysicsLOD<Int>(world: world, maximumEntries: 4)
        for id in 1...4 {
            try lod.register(id, position: [Float(id), 0, 0], halfExtent: [0.1, 0.1, 0.1])
        }
        XCTAssertEqual(try lod.update(observer: .zero, grant: .init(maxActive: 3, maxChanges: 3)).active, 3)

        let limits = try XCTUnwrap(ResourceResidencyBudgetLimits(
            maximumDecodePeakEstimatedBytes: 100, maximumStagingEstimatedBytes: 100,
            maximumResidentEstimatedBytes: 100, maximumInFlightRetirementEstimatedBytes: 100,
            maximumTotalEstimatedBytes: 100, maximumTotalLogicalBytes: 100, maximumLiveLeaseCount: 8))
        let thresholds = try XCTUnwrap(ResourcePressurePolicy.ByteThresholds(
            lowWaterBytes: 20, warningBytes: 60, criticalBytes: 80))
        let configuration = try XCTUnwrap(ResourcePressurePolicy.Configuration(
            budgetLimits: limits, engineEstimateThresholds: thresholds,
            maximumOptionalAdmissionEstimatedBytes: 25, maximumResidencyReductionEstimatedBytes: 20,
            minimumRecoverySamples: 2, recoveryCooldownNanoseconds: 0, observesSystemPressure: false))
        let budget = ResourceResidencyBudget(limits: limits)
        var policy = ResourcePressurePolicy(configuration: configuration)
        let pressure = policy.evaluate(.init(residency: budget.snapshot, systemPressure: nil,
                                             monotonicTimeNanoseconds: 100))
        let orchestrator = try XCTUnwrap(OptionalWorkOrchestrator(maximumPhysicsBodies: 4,
            maximumPhysicsChanges: 2, cpuWarningRatio: 0.8, cpuCriticalRatio: 1))

        let plan = try XCTUnwrap(orchestrator.plan(pressure: pressure, cpuRatio: 0.5,
            cpuSampledAtMonotonicNanoseconds: 100, atMonotonicTimeNanoseconds: 100,
            maximumSampleAgeNanoseconds: 10, activePhysics: 3,
            physicsAdmissionBytes: 10, streamingAdmissionBytes: 10))
        XCTAssertTrue(plan.physicsAdmissionGranted)

        // The active set changes after planning. Expiry must still prevent this cached
        // target from filling the newly available slots.
        XCTAssertEqual(try lod.update(observer: .zero, grant: .init(maxActive: 1, maxChanges: 2)).active, 1)
        let expired = plan.physicsGrant(atMonotonicTimeNanoseconds: 111)
        XCTAssertEqual(expired.maxAdmissions, 0)
        let afterExpiry = try lod.update(observer: .zero,
            grant: .init(maxActive: expired.maxActive, maxChanges: expired.maxChanges,
                         maxAdmissions: expired.maxAdmissions))
        XCTAssertEqual(afterExpiry.promoted, 0)
        XCTAssertEqual(afterExpiry.active, 1)

        // A no-admission replacement plan made at its target cannot be reused after a
        // later demotion to recreate the body it did not authorize.
        XCTAssertEqual(try lod.update(observer: .zero, grant: .init(maxActive: 4, maxChanges: 3)).active, 4)
        var secondPolicy = ResourcePressurePolicy(configuration: configuration)
        let currentPressure = secondPolicy.evaluate(.init(residency: budget.snapshot, systemPressure: nil,
                                                          monotonicTimeNanoseconds: 200))
        let atCapacity = try XCTUnwrap(orchestrator.plan(pressure: currentPressure, cpuRatio: 0.5,
            cpuSampledAtMonotonicNanoseconds: 200, atMonotonicTimeNanoseconds: 200,
            maximumSampleAgeNanoseconds: 10, activePhysics: 4,
            physicsAdmissionBytes: 10, streamingAdmissionBytes: 10))
        XCTAssertFalse(atCapacity.physicsAdmissionGranted)
        let replacementGrant = atCapacity.physicsGrant(atMonotonicTimeNanoseconds: 200)
        XCTAssertEqual(replacementGrant.maxAdmissions, 0)
        XCTAssertEqual(try lod.update(observer: .zero, grant: .init(maxActive: 3, maxChanges: 1)).active, 3)
        let afterReuse = try lod.update(observer: .zero,
            grant: .init(maxActive: replacementGrant.maxActive, maxChanges: replacementGrant.maxChanges,
                         maxAdmissions: replacementGrant.maxAdmissions))
        XCTAssertEqual(afterReuse.promoted, 0)
        XCTAssertEqual(afterReuse.active, 3)
    }
}
