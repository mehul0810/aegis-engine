import XCTest
import AegisCore

final class EntitySimulationTests: XCTestCase {
    private func position(_ x: Double) throws -> WorldPosition {
        try XCTUnwrap(WorldPosition(meters: [x, 0, 0]))
    }

    private func state(_ x: Double, _ cell: UInt64,
                       _ activation: EntitySimulation.Activation = .active) throws -> EntitySimulation.State {
        let pose = try XCTUnwrap(SceneRenderPose(position: position(x), orientation: .identity))
        return EntitySimulation.State(pose: pose, cell: cell, activation: activation)
    }

    private func makeStore(_ capacity: Int = 8, candidates: Int = 8) throws -> EntitySimulation {
        try EntitySimulation(capacity: capacity, maximumCellsPerTick: min(capacity, 4),
                             maximumCandidatesPerTick: candidates,
                             maximumMutationsPerTick: capacity, maximumQueuedDestructions: capacity)
    }

    func testFixedClockTransferAndRebaseKeepAbsoluteStateAndOrder() throws {
        let sim = try makeStore()
        let entity = try sim.create(state(1_000_001, 10))
        let other = try sim.create(state(1_000_002, 10))
        _ = try sim.create(state(1_000_003, 10, .dormant))
        var clock = FixedStepClock(configuration: .default60Hz)
        let due = clock.advance(elapsedSeconds: 1.0 / 30.0)
        XCTAssertEqual(due.fixedSteps, 2)
        var visited: [[SimulationEntity]] = []
        for step in 0..<due.fixedSteps {
            let result = try sim.tick(seconds: clock.configuration.stepIntervalSeconds,
                        activeCells: step == 0 ? [10] : [11, 10],
                        origin: position(step == 0 ? 1_000_000 : 1_000_001),
                        maximumAxisOffsetMeters: 20) { tick in
                visited.append(tick.activeEntities.map(\.entity))
                if step == 0 {
                    XCTAssertEqual(tick.activeEntities.map(\.localPosition.x), [1, 2])
                    return [.set(entity, try state(1_000_001, 11))]
                }
                XCTAssertEqual(tick.activeEntities.map(\.localPosition.x), [0, 1])
                XCTAssertEqual(tick.activeEntities[0].state.pose.position.meters.x, 1_000_001)
                return []
            }
            XCTAssertEqual(result.tick.index, UInt64(step))
        }
        XCTAssertEqual(visited, [[entity, other], [entity, other]])
        XCTAssertEqual(sim.completedTicks, 2)
    }

    func testInvalidMutationBatchRollsBackTransferAndQueueThenRetries() throws {
        let sim = try makeStore()
        let entity = try sim.create(state(2, 1))
        let old = try sim.create(state(3, 1))
        try sim.enqueueDestroy(old)
        try sim.destroy(old)
        let replacement = try sim.create(state(4, 1))
        let replacementState = try state(5, 2)
        XCTAssertThrowsError(try sim.tick(seconds: 1, activeCells: [1], origin: position(0),
                            maximumAxisOffsetMeters: 10) { _ in
            [.set(entity, replacementState), .destroy(old)]
        }) { XCTAssertEqual($0 as? EntitySimulation.Error, .invalidEntity) }
        XCTAssertEqual(sim.completedTicks, 0)
        XCTAssertEqual(sim.queuedDestructionCount, 1)
        let first = try sim.tick(seconds: 1, activeCells: [1], origin: position(0),
                                 maximumAxisOffsetMeters: 10) { tick in
            XCTAssertEqual(tick.activeEntities.map(\.entity), [entity, replacement])
            XCTAssertEqual(tick.activeEntities.map(\.localPosition.x), [2, 4])
            return [.set(entity, replacementState)]
        }
        XCTAssertEqual(first.deferredResults, [.staleTarget])
        let second = try sim.tick(seconds: 1, activeCells: [1, 2], origin: position(0),
                                  maximumAxisOffsetMeters: 10) { _ in [] }
        XCTAssertEqual(second.tick.activeEntities.map(\.entity), [replacement, entity])
        XCTAssertEqual(second.tick.activeEntities.map(\.localPosition.x), [4, 5])
    }

    func testReentrancyLimitsAndFailedLocalConversionDoNotRunOrCommit() throws {
        let sim = try makeStore(2, candidates: 1)
        let entity = try sim.create(state(50, 1))
        _ = try sim.create(state(0, 1, .dormant))
        try sim.enqueueDestroy(entity)
        var calls = 0
        XCTAssertThrowsError(try sim.tick(seconds: 1, activeCells: [1], origin: position(0),
                                           maximumAxisOffsetMeters: 1) { _ in calls += 1; return [] }) {
            XCTAssertEqual($0 as? EntitySimulation.Error, .tooManyCandidates)
        }
        XCTAssertThrowsError(try sim.tick(seconds: 1, activeCells: [1, 1], origin: position(0),
                                           maximumAxisOffsetMeters: 100) { _ in [] }) {
            XCTAssertEqual($0 as? EntitySimulation.Error, .duplicateCell)
        }
        XCTAssertEqual(calls, 0)
        XCTAssertEqual(sim.queuedDestructionCount, 1)
        XCTAssertEqual(sim.completedTicks, 0)
        XCTAssertThrowsError(try sim.tick(seconds: 1, activeCells: [], origin: position(0),
                                           maximumAxisOffsetMeters: 10) { _ in
            try sim.destroy(entity)
            return []
        }) { XCTAssertEqual($0 as? EntitySimulation.Error, .reentrantCall) }
        XCTAssertEqual(sim.count, 2)
        XCTAssertEqual(sim.queuedDestructionCount, 1)
        XCTAssertEqual(sim.completedTicks, 0)
    }

    func testPositionAndDuplicateMutationFailuresLeaveStateUnchanged() throws {
        let sim = try makeStore()
        let entity = try sim.create(state(100, 1))
        XCTAssertThrowsError(try sim.tick(seconds: 1, activeCells: [1], origin: position(0),
                                           maximumAxisOffsetMeters: 1) { _ in [] }) {
            XCTAssertEqual($0 as? EntitySimulation.Error, .positionOutsideLocalFrame)
        }
        let newState = try state(101, 2)
        XCTAssertThrowsError(try sim.tick(seconds: 1, activeCells: [1], origin: position(100),
                                          maximumAxisOffsetMeters: 5) { _ in
            [.set(entity, newState), .destroy(entity)]
        }) { XCTAssertEqual($0 as? EntitySimulation.Error, .duplicateMutation) }
        let result = try sim.tick(seconds: 1, activeCells: [1, 2], origin: position(100),
                                  maximumAxisOffsetMeters: 5) { _ in [] }
        XCTAssertEqual(result.tick.activeEntities.map(\.entity), [entity])
        XCTAssertEqual(result.tick.activeEntities.first?.state.cell, 1)
        XCTAssertEqual(result.tick.activeEntities.first?.localPosition.x, 0)
    }

    func testColumnDoesNotKeepSimulationAlive() throws {
        var owner: EntitySimulation? = try makeStore()
        let column = EntitySimulation.Components<Int>(in: try XCTUnwrap(owner))
        let entity = try XCTUnwrap(owner?.create(state(1, 1)))
        try column.set(1, for: entity)
        owner = nil
        XCTAssertNil(column[entity])
        XCTAssertThrowsError(try column.set(2, for: entity))
    }

    func testComponentsRespectOwnershipTickBoundaryAndRecycledSlots() throws {
        let sim = try makeStore(1, candidates: 1)
        let column = EntitySimulation.Components<Int>(in: sim)
        let entity = try sim.create(state(1, 1))
        let foreignStore = try makeStore()
        let foreign = try foreignStore.create(state(1, 1))
        try column.set(42, for: entity)
        XCTAssertThrowsError(try column.set(7, for: foreign))
        XCTAssertNil(column[foreign])
        try sim.enqueueDestroy(entity)
        _ = try sim.tick(seconds: 1 / 60, activeCells: [1], origin: position(0),
                         maximumAxisOffsetMeters: 5) { tick in
            XCTAssertEqual(tick.activeEntities.compactMap { column[$0.entity] }, [42])
            XCTAssertThrowsError(try column.set(nil, for: entity))
            return []
        }
        XCTAssertNil(column[entity])
        let replacement = try sim.create(state(1, 1))
        XCTAssertNil(column[replacement])
        XCTAssertThrowsError(try column.set(3, for: entity))
        try column.set(4, for: replacement)
        XCTAssertEqual(column[replacement], 4)
        try column.set(nil, for: replacement)
        XCTAssertNil(column[replacement])
    }

    func testIndexedComponentJoinIsOrderedOwnedAndRejectsStaleGenerations() throws {
        let sim = try makeStore(6, candidates: 6)
        let one = try sim.create(state(1, 1))
        let two = try sim.create(state(2, 2))
        let three = try sim.create(state(3, 1))
        let dormant = try sim.create(state(4, 1, .dormant))
        let first = EntitySimulation.Components<Int>(in: sim)
        let second = EntitySimulation.Components<String>(in: sim)
        for entity in [one, two, three, dormant] { try first.set(1, for: entity) }
        try second.set("one", for: one)
        try second.set("two", for: two)
        try second.set("dormant", for: dormant)
        let tick = try sim.tick(seconds: 1 / 60, activeCells: [2, 1], origin: position(0),
                                maximumAxisOffsetMeters: 10) { _ in [] }.tick
        let index = try sim.queryIndex(for: tick)
        let joined = try sim.query(first, second, in: index)
        XCTAssertEqual(joined.map(\.active.entity), [two, one])
        XCTAssertEqual(joined.map(\.second), ["two", "one"])

        let foreign = try makeStore()
        try second.set(nil, for: dormant)
        XCTAssertEqual(try sim.query(first, second, in: index).map(\.active.entity), [two, one])
        XCTAssertEqual(try sim.query(second, first, in: index).map(\.active.entity), [two, one])
        let foreignColumn = EntitySimulation.Components<Int>(in: foreign)
        XCTAssertThrowsError(try foreign.queryIndex(for: tick))
        XCTAssertThrowsError(try sim.query(foreignColumn, second, in: index))

        try sim.destroy(two)
        let replacement = try sim.create(state(5, 2))
        try first.set(2, for: replacement)
        try second.set("replacement", for: replacement)
        XCTAssertEqual(try sim.query(first, second, in: index).map(\.active.entity), [one])
        try second.set(nil, for: one)
        XCTAssertTrue(try sim.query(first, second, in: index).isEmpty)
    }

    func testTickScaleWithChurnAndCellTransfer() throws {
        let origin = try position(0)
        let near = try state(1, 1), other = try state(2, 2), far = try state(1_000_000, 3, .dormant)
        for (registered, active) in [(128, 128), (10_000, 128), (10_000, 1_024)] {
            let sim = try EntitySimulation(capacity: registered, maximumCellsPerTick: 2,
                maximumCandidatesPerTick: active, maximumMutationsPerTick: 1, maximumQueuedDestructions: 1)
            let traveler = try sim.create(near)
            let tags = EntitySimulation.Components<Int>(in: sim)
            try tags.set(1, for: traveler)
            for i in 1..<(registered - 1) { _ = try sim.create(i < active - 1 ? near : far) }
            var transient = try sim.create(near)
            var times: [Double] = []
            for index in 0..<120 {
                var matches = 0
                let start = DispatchTime.now().uptimeNanoseconds
                try sim.enqueueDestroy(traveler)
                let canceled = try sim.cancelQueuedDestructions()
                try sim.enqueueDestroy(transient)
                let result = try sim.tick(seconds: 1.0 / 60, activeCells: [1, 2], origin: origin,
                    maximumAxisOffsetMeters: 5) { tick in
                    for item in tick.activeEntities { matches += tags[item.entity] ?? 0 }
                    return [.set(traveler, index.isMultiple(of: 2) ? other : near)]
                }
                let old = transient
                transient = try sim.create(near)
                let elapsed = DispatchTime.now().uptimeNanoseconds - start
                XCTAssertEqual(matches, 1)
                XCTAssertEqual(canceled, 1)
                if index >= 20 { times.append(Double(elapsed) / 1e6) }
                XCTAssertEqual(result.tick.candidatesExamined, active)
                XCTAssertEqual(result.tick.activeEntities.count, active)
                let endpoint = index.isMultiple(of: 2) ? result.tick.activeEntities.first : result.tick.activeEntities.last
                XCTAssertEqual(endpoint?.entity, traveler)
                XCTAssertEqual(result.deferredResults, [.destroyed])
                XCTAssertNotEqual(transient, old)
                XCTAssertEqual(sim.count, registered)
            }
            let stats = try XCTUnwrap(FrameStatistics(milliseconds: times))
            print("Entity ticks with component lookup and cancellation registered=\(registered) active=\(active) p95_ms=\(stats.p95Milliseconds) p99_ms=\(stats.p99Milliseconds)")
        }
    }

    func testRejectedBudgetsAndForeignMutationsDoNotConsumeATick() throws {
        for invalid in [Int.min, 0, EntitySimulation.maximumStoreCapacity + 1] {
            XCTAssertThrowsError(try EntitySimulation(capacity: invalid, maximumCellsPerTick: 1,
                maximumCandidatesPerTick: 1, maximumMutationsPerTick: 1, maximumQueuedDestructions: 1))
        }
        let sim = try makeStore(1, candidates: 1)
        let local = try sim.create(state(1, 1))
        let foreign = try makeStore().create(state(2, 2))
        try sim.enqueueDestroy(local)
        XCTAssertThrowsError(try sim.enqueueDestroy(local)) {
            XCTAssertEqual($0 as? EntitySimulation.Error, .mutationQueueFull)
        }
        let origin = try position(0)
        for (batch, expected) in [([EntitySimulation.Mutation.destroy(foreign)], EntitySimulation.Error.invalidEntity),
                                  ([.destroy(local), .destroy(foreign)], .tooManyMutations)] {
            XCTAssertThrowsError(try sim.tick(seconds: 1, activeCells: [1], origin: origin,
                                              maximumAxisOffsetMeters: 10) { _ in batch }) {
                XCTAssertEqual($0 as? EntitySimulation.Error, expected)
            }
        }
        XCTAssertEqual(sim.queuedDestructionCount, 1)
        XCTAssertEqual(sim.count, 1)
        XCTAssertEqual(sim.completedTicks, 0)
    }

    func testTenThousandRegisteredOnlyExaminesSelectedCellAndCancellation() throws {
        let sim = try EntitySimulation(capacity: 10_000, maximumCellsPerTick: 2,
             maximumCandidatesPerTick: 128, maximumMutationsPerTick: 128, maximumQueuedDestructions: 10)
        let near = try state(1, 1)
        let far = try state(1_000_000, 2)
        var first: SimulationEntity?
        for index in 0..<10_000 {
            let entity = try sim.create(index < 128 ? near : far)
            if index == 0 { first = entity }
        }
        try sim.enqueueDestroy(try XCTUnwrap(first))
        XCTAssertEqual(try sim.cancelQueuedDestructions(), 1)
        let result = try sim.tick(seconds: 1.0 / 60, activeCells: [1], origin: position(0),
                                  maximumAxisOffsetMeters: 5) { _ in [] }
        XCTAssertEqual(result.tick.candidatesExamined, 128)
        XCTAssertEqual(result.tick.activeEntities.count, 128)
        XCTAssertEqual(sim.count, 10_000)
        XCTAssertThrowsError(try sim.tick(seconds: 1, activeCells: [2], origin: position(0),
                                           maximumAxisOffsetMeters: 5) { _ in [] }) {
            XCTAssertEqual($0 as? EntitySimulation.Error, .tooManyCandidates)
        }
    }
}

extension EntitySimulationTests {
    func testStreamedWindowHeldSeamRetryForwardAndReverseAcrossRebases() throws {
        let sim = try makeStore()
        let startOrigin = try position(1_000_000)
        let nextOrigin = try position(1_000_100)
        typealias Window = WorldSectorWindow<UInt64, UInt64>
        let start = Window.Request(id: 1, origin: startOrigin, residentBytes: 10, generationID: 2)
        let next = Window.Request(id: 2, origin: nextOrigin, residentBytes: 10, generationID: 3)
        var window = try XCTUnwrap(Window(maximumSectors: 2, maximumSectorBytes: 10,
                                          maximumResidentBytes: 20))
        let valid: (Window.Request, UInt64) -> Bool = { $0.generationID == $1 }
        try window.reconcile([start], validate: valid) { $0.generationID }
        let actor = try sim.create(state(1_000_001, 1))

        // Keep the committed sector resident while validating the next generation.
        XCTAssertThrowsError(try window.reconcile([start, next], validate: valid) { _ in 999 }) {
            XCTAssertEqual($0 as? Window.Rejection, .payloadDoesNotMatchRequest)
        }
        XCTAssertEqual(window.payload(for: 1, generationID: 2), 2)
        XCTAssertNil(window.payload(for: 2, generationID: 3))
        let held = try sim.tick(seconds: 1.0 / 60, activeCells: [1], origin: startOrigin,
                                maximumAxisOffsetMeters: 10) { _ in [] }
        XCTAssertEqual(held.tick.activeEntities.map(\.entity), [actor])
        XCTAssertEqual(held.tick.activeEntities.map(\.localPosition.x), [1])

        // On retry, admit the destination before committing its cell and origin.
        try window.reconcile([start, next], validate: valid) { $0.generationID }
        _ = try sim.tick(seconds: 1.0 / 60, activeCells: [1], origin: startOrigin,
                         maximumAxisOffsetMeters: 10) { _ in
            [.set(actor, try state(1_000_102, 2))]
        }
        try window.reconcile([next], validate: valid) { $0.generationID }
        let forward = try sim.tick(seconds: 1.0 / 60, activeCells: [2], origin: nextOrigin,
                                   maximumAxisOffsetMeters: 10) { _ in [] }
        XCTAssertEqual(forward.tick.activeEntities.map(\.entity), [actor])
        XCTAssertEqual(forward.tick.activeEntities.map(\.localPosition.x), [2])
        XCTAssertNil(window.payload(for: 1))

        // Reverse the same route and reset to the original position.
        try window.reconcile([next, start], validate: valid) { $0.generationID }
        _ = try sim.tick(seconds: 1.0 / 60, activeCells: [2], origin: nextOrigin,
                         maximumAxisOffsetMeters: 10) { _ in
            [.set(actor, try state(1_000_001, 1))]
        }
        try window.reconcile([start], validate: valid) { $0.generationID }
        let reset = try sim.tick(seconds: 1.0 / 60, activeCells: [1], origin: startOrigin,
                                 maximumAxisOffsetMeters: 10) { _ in [] }
        XCTAssertEqual(reset.tick.activeEntities.map(\.entity), held.tick.activeEntities.map(\.entity))
        XCTAssertEqual(reset.tick.activeEntities.map(\.state), held.tick.activeEntities.map(\.state))
        XCTAssertEqual(reset.tick.activeEntities.map(\.localPosition), held.tick.activeEntities.map(\.localPosition))
        XCTAssertNil(window.payload(for: 2))
        XCTAssertEqual(window.residentBytes, 10)
    }
}
