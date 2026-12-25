import AegisCore
import XCTest

final class SimulationDetailReceiptTests: XCTestCase {
    private func grant() throws -> OptionalWorkOrchestrator.Plan {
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
        return try XCTUnwrap(policy.plan(pressure: normal, cpuRatio: 0.2, cpuSampledAtMonotonicNanoseconds: 10,
            atMonotonicTimeNanoseconds: 10, maximumSampleAgeNanoseconds: 1,
            activePhysics: 0, physicsAdmissionBytes: 0, streamingAdmissionBytes: 0))
    }

    private struct Fixture {
        let store: EntitySimulation
        let ids: EntitySimulation.PersistentIdentities<UInt64>
        let detail: EntitySimulation.DetailReceipts
        let origin: WorldPosition
        let pose: SceneRenderPose
        let actor: SimulationEntity
        let critical: SimulationEntity
        let grant: OptionalWorkOrchestrator.Plan

        func run(now: UInt64 = 10,
                 body: (EntitySimulation.Tick, EntitySimulation.DetailReceipts.Plan) throws -> [EntitySimulation.Mutation])
            throws -> EntitySimulation.TickResult {
            try store.tick(seconds: 1, activeCells: [1,2], origin: origin, maximumAxisOffsetMeters: 1) { tick in
                let plan = try detail.prepare(in: tick, grant: grant, now: now,
                    maximumOptional: 1, nearDistance: 1, distantInterval: 3) { active in
                    .init(critical: active.entity == critical, visible: false, distance: 10, predictedDistance: 10)
                }
                return try body(tick, plan)
            }
        }
    }

    private func fixture() throws -> Fixture {
        let store = try EntitySimulation(capacity: 2, maximumCellsPerTick: 2,
            maximumCandidatesPerTick: 2, maximumMutationsPerTick: 2, maximumQueuedDestructions: 1)
        let ids = EntitySimulation.PersistentIdentities<UInt64>(in: store)
        let origin = try XCTUnwrap(WorldPosition(meters: .zero))
        let pose = try XCTUnwrap(SceneRenderPose(position: origin, orientation: .identity))
        let actor = try store.create(.init(pose: pose, cell: 1, activation: .active))
        let critical = try store.create(.init(pose: pose, cell: 2, activation: .active))
        try ids.bind(9, to: actor)
        try ids.bind(10, to: critical)
        return .init(store: store, ids: ids, detail: .init(in: store, identities: ids),
                     origin: origin, pose: pose, actor: actor, critical: critical, grant: try grant())
    }

    func testRejectedTickAndRetryDoNotAdvanceHistory() throws {
        let f = try fixture()
        XCTAssertThrowsError(try f.run { tick, plan in
            XCTAssertEqual(plan.optional, [9])
            XCTAssertEqual(plan.mandatory, [10])
            try f.detail.report(plan, in: tick, completed: [9,10])
            return [.destroy(f.actor), .destroy(f.actor)] // refuses the outer tick
        })
        XCTAssertEqual(f.store.completedTicks, 0)
        XCTAssertNil(f.detail.lastAcceptedDetailTick(for: 9))
        let retry = try f.run { tick, plan in
            XCTAssertEqual(plan.optional, [9])
            try f.detail.report(plan, in: tick, completed: [10]) // optional work failed
            return []
        }
        XCTAssertEqual(try f.detail.commit(after: retry), 1)
        XCTAssertEqual(f.detail.lastAcceptedDetailTick(for: 10), 0)
        XCTAssertNil(f.detail.lastAcceptedDetailTick(for: 9))
        XCTAssertThrowsError(try f.detail.commit(after: retry))
        let next = try f.run { tick, plan in
            XCTAssertEqual(plan.optional, [9]) // no false cadence credit
            try f.detail.report(plan, in: tick, completed: [9,10])
            return []
        }
        XCTAssertEqual(try f.detail.commit(after: next), 2)
        XCTAssertEqual(f.detail.lastAcceptedDetailTick(for: 9), 1)
    }

    func testCriticalReceiptFloorAndExpiredGrant() throws {
        let f = try fixture()
        XCTAssertThrowsError(try f.run(now: 12) { tick, plan in
            XCTAssertEqual(plan.optional, [])
            XCTAssertEqual(plan.mandatory, [10])
            try f.detail.report(plan, in: tick, completed: [])
            return []
        }) {
            XCTAssertEqual($0 as? EntitySimulation.DetailReceipts.Failure, .missingMandatory)
        }
        XCTAssertEqual(f.store.completedTicks, 0)
        let accepted = try f.run(now: 12) { tick, plan in
            XCTAssertThrowsError(try f.detail.report(plan, in: tick, completed: [9,10]))
            try f.detail.report(plan, in: tick, completed: [10])
            return []
        }
        XCTAssertEqual(try f.detail.commit(after: accepted), 1)
        XCTAssertNil(f.detail.lastAcceptedDetailTick(for: 9))
    }

    func testDormancyHandoffAndRecycledHandleNeverShareCadence() throws {
        let f = try fixture()
        let initial = try f.run { tick, plan in
            try f.detail.report(plan, in: tick, completed: [9,10])
            return [.set(f.actor, .init(pose: f.pose, cell: 2, activation: .dormant))]
        }
        XCTAssertEqual(try f.detail.commit(after: initial), 2)
        let dormant = try f.run { tick, plan in
            XCTAssertTrue(plan.optional.isEmpty)
            try f.detail.report(plan, in: tick, completed: [10])
            return [.set(f.actor, .init(pose: f.pose, cell: 2, activation: .active))]
        }
        _ = try f.detail.commit(after: dormant)
        XCTAssertEqual(f.detail.lastAcceptedDetailTick(for: 9), 0)
        let resumed = try f.run { tick, plan in
            XCTAssertTrue(plan.optional.isEmpty) // same ID, same handle, not due yet
            try f.detail.report(plan, in: tick, completed: [10])
            return [.destroy(f.actor)]
        }
        _ = try f.detail.commit(after: resumed)
        XCTAssertNil(f.detail.lastAcceptedDetailTick(for: 9))
        let replacement = try f.store.create(.init(pose: f.pose, cell: 1, activation: .active))
        try f.ids.bind(9, to: replacement)
        XCTAssertNil(f.detail.lastAcceptedDetailTick(for: 9))
        let accepted = try f.run { tick, plan in
            XCTAssertEqual(plan.optional, [9])
            try f.detail.report(plan, in: tick, completed: [9,10])
            return [.destroy(replacement)]
        }
        XCTAssertEqual(try f.detail.commit(after: accepted), 1)
        XCTAssertNil(f.detail.lastAcceptedDetailTick(for: 9))
    }
}
