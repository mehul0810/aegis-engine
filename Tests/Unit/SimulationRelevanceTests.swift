import AegisCore
import XCTest

final class SimulationRelevanceTests: XCTestCase {
    private func plan(cpu: Double? = 0.2) throws -> OptionalWorkOrchestrator.Plan {
        let limits = try XCTUnwrap(ResourceResidencyBudgetLimits(maximumDecodePeakEstimatedBytes: 100,
            maximumStagingEstimatedBytes: 100, maximumResidentEstimatedBytes: 100,
            maximumInFlightRetirementEstimatedBytes: 100, maximumTotalEstimatedBytes: 100,
            maximumTotalLogicalBytes: 100, maximumLiveLeaseCount: 8))
        let config = try XCTUnwrap(ResourcePressurePolicy.Configuration(budgetLimits: limits,
            engineEstimateThresholds: XCTUnwrap(.init(lowWaterBytes: 20, warningBytes: 60, criticalBytes: 80)),
            maximumOptionalAdmissionEstimatedBytes: 25, maximumResidencyReductionEstimatedBytes: 20,
            minimumRecoverySamples: 2, recoveryCooldownNanoseconds: 0, observesSystemPressure: false))
        var pressure = ResourcePressurePolicy(configuration: config)
        let normal = pressure.evaluate(.init(residency: ResourceResidencyBudget(limits: limits).snapshot,
            systemPressure: nil, monotonicTimeNanoseconds: 10))
        let policy = try XCTUnwrap(OptionalWorkOrchestrator(maximumPhysicsBodies: 4,
            maximumPhysicsChanges: 2, cpuWarningRatio: 0.8, cpuCriticalRatio: 1))
        return try XCTUnwrap(policy.plan(pressure: normal, cpuRatio: cpu, cpuSampledAtMonotonicNanoseconds: 10,
            atMonotonicTimeNanoseconds: 10, maximumSampleAgeNanoseconds: 1,
            activePhysics: 0, physicsAdmissionBytes: 0, streamingAdmissionBytes: 0))
    }

    func testPressureNeverDropsAuthorityOrPromotesExpiredDetail() throws {
        let fresh = try plan()
        XCTAssertFalse(fresh.allowsSimulationDetail(atMonotonicTimeNanoseconds: 9))
        XCTAssertFalse(fresh.allowsSimulationDetail(atMonotonicTimeNanoseconds: 12))
        XCTAssertFalse(try plan(cpu: nil).allowsSimulationDetail(atMonotonicTimeNanoseconds: 10))
        XCTAssertFalse(try plan(cpu: 0.8).allowsSimulationDetail(atMonotonicTimeNanoseconds: 10))
        let origin = try XCTUnwrap(WorldPosition(meters: .zero))
        let pose = try XCTUnwrap(SceneRenderPose(position: origin, orientation: .identity))
        let store = try EntitySimulation(capacity: 4, maximumCellsPerTick: 4,
            maximumCandidatesPerTick: 4, maximumMutationsPerTick: 4, maximumQueuedDestructions: 1)
        for id: UInt64 in [4, 3, 2, 1] { _ = try store.create(.init(pose: pose, cell: id, activation: .active)) }
        var last = [UInt64: UInt64]()
        var sequence = [UInt64]()
        for index in 0..<8 {
            let result = try store.tick(seconds: 1.0 / 60, activeCells: [4, 3, 2, 1],
                                        origin: origin, maximumAxisOffsetMeters: 1) { tick in
                let detail = try tick.selectDetail(plan: fresh, now: index == 3 ? 12 : 11,
                                                   maximumOptional: 1, nearDistance: 2, distantInterval: 3) { item in
                    let id = item.state.cell
                    return .init(id: id, critical: id == 4, visible: false, distance: 20,
                                 predictedDistance: id == 3 ? 1 : 20, lastDetailTick: last[id])
                }
                XCTAssertEqual(detail.mandatory, [4])
                XCTAssertLessThanOrEqual(detail.optional.count, 1)
                if index == 3 { XCTAssertTrue(detail.optional.isEmpty) }
                for id in detail.optional { sequence.append(id); last[id] = tick.index }
                return []
            }
            XCTAssertEqual(result.tick.activeEntities.count, 4)
        }
        XCTAssertEqual(Array(sequence.prefix(3)), [3, 1, 2])
        XCTAssertEqual(Set(sequence.dropFirst(3)), [1, 2, 3])
        XCTAssertEqual(store.completedTicks, 8)
    }

    func testInvalidObservationRejectsWholeTickBeforeRetry() throws {
        let fresh = try plan()
        let origin = try XCTUnwrap(WorldPosition(meters: .zero))
        let pose = try XCTUnwrap(SceneRenderPose(position: origin, orientation: .identity))
        let store = try EntitySimulation(capacity: 2, maximumCellsPerTick: 2,
            maximumCandidatesPerTick: 2, maximumMutationsPerTick: 2, maximumQueuedDestructions: 1)
        for id in 1...2 { _ = try store.create(.init(pose: pose, cell: UInt64(id), activation: .active)) }
        func run(_ distance: Double, duplicate: Bool, previous: UInt64?) throws {
            try store.tick(seconds: 1, activeCells: [1, 2], origin: origin, maximumAxisOffsetMeters: 1) { tick in
                _ = try tick.selectDetail(plan: fresh, now: 10, maximumOptional: 0, nearDistance: 5,
                                          distantInterval: 2) {
                    .init(id: duplicate ? 1 : $0.state.cell, critical: true, visible: false,
                          distance: distance, predictedDistance: 0, lastDetailTick: previous)
                }
                return []
            }
        }
        XCTAssertThrowsError(try run(.nan, duplicate: false, previous: nil))
        XCTAssertThrowsError(try run(1, duplicate: true, previous: nil))
        XCTAssertThrowsError(try run(1, duplicate: false, previous: 0))
        XCTAssertEqual(store.completedTicks, 0)
        try run(1, duplicate: false, previous: nil)
        XCTAssertEqual(store.completedTicks, 1)
    }
}
