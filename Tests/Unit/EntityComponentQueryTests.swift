import XCTest
@testable import AegisCore

final class EntityComponentQueryTests: XCTestCase {
    private func cell(_ id: UInt64) -> EntityCellID {
        EntityCellID(rawValue: id)
    }

    private func transform(_ x: Double) throws -> SceneRenderPose {
        let position = try XCTUnwrap(WorldPosition(meters: [x, 0, 0]))
        return try XCTUnwrap(SceneRenderPose(position: position, orientation: .identity))
    }

    func testActiveCellQueryRequiresComponentsAndOrdersByStableSlotOnReplay() throws {
        var replayedSlots: [[Int]] = []
        for _ in 0..<2 {
            let registry = try XCTUnwrap(EntityRegistry(capacity: 6))
            let entities = try (0..<6).map { _ in try XCTUnwrap(registry.create()) }
            let targetCell = cell(91)
            for entity in entities.reversed() {
                XCTAssertTrue(registry.setCellMembership(targetCell, for: entity))
            }
            XCTAssertTrue(registry.setCellMembership(cell(92), for: entities[5]))

            for index in [4, 2, 0, 3] {
                XCTAssertTrue(registry.setTransform(try transform(Double(index)), for: entities[index]))
            }
            for index in [4, 2, 0, 3] {
                XCTAssertTrue(registry.setActivation(index == 2 ? .dormant : .active,
                                                     for: entities[index]))
            }

            let result = registry.activeEntities(in: targetCell)
            XCTAssertEqual(result.candidatesExamined, 5)
            XCTAssertEqual(result.activeEntities.map { $0.entity.slot }, [0, 3, 4])
            XCTAssertEqual(result.activeEntities.map { $0.transform.position.meters.x }, [0, 3, 4])
            replayedSlots.append(result.activeEntities.map { $0.entity.slot })
        }
        XCTAssertEqual(replayedSlots[0], replayedSlots[1])
    }

    func testCellTransferComponentRemovalAndActivationUpdateQueryMembership() throws {
        let registry = try XCTUnwrap(EntityRegistry(capacity: 1))
        let entity = try XCTUnwrap(registry.create())
        let oldCell = cell(1)
        let newCell = cell(2)
        XCTAssertTrue(registry.setTransform(try transform(4), for: entity))
        XCTAssertTrue(registry.setCellMembership(oldCell, for: entity))
        XCTAssertTrue(registry.setActivation(.active, for: entity))
        XCTAssertEqual(registry.activeEntities(in: oldCell).activeEntities.count, 1)

        XCTAssertTrue(registry.setCellMembership(newCell, for: entity))
        XCTAssertEqual(registry.activeEntities(in: oldCell).candidatesExamined, 0)
        XCTAssertEqual(registry.activeEntities(in: newCell).activeEntities.map { $0.entity }, [entity])

        XCTAssertTrue(registry.setActivation(.dormant, for: entity))
        XCTAssertEqual(registry.activeEntities(in: newCell).candidatesExamined, 1)
        XCTAssertTrue(registry.activeEntities(in: newCell).activeEntities.isEmpty)
        XCTAssertTrue(registry.setActivation(.active, for: entity))
        XCTAssertTrue(registry.removeActivation(for: entity))
        XCTAssertTrue(registry.activeEntities(in: newCell).activeEntities.isEmpty)
        XCTAssertTrue(registry.setActivation(.active, for: entity))
        XCTAssertTrue(registry.removeTransform(for: entity))
        XCTAssertTrue(registry.activeEntities(in: newCell).activeEntities.isEmpty)
        XCTAssertTrue(registry.setTransform(try transform(5), for: entity))
        XCTAssertTrue(registry.removeCellMembership(for: entity))
        XCTAssertEqual(registry.activeEntities(in: newCell).candidatesExamined, 0)
    }

    func testDestroyClearsComponentsAndStaleOrForeignHandlesCannotRepopulateThem() throws {
        let registry = try XCTUnwrap(EntityRegistry(capacity: 1))
        let foreignRegistry = try XCTUnwrap(EntityRegistry(capacity: 1))
        let entity = try XCTUnwrap(registry.create())
        let foreign = try XCTUnwrap(foreignRegistry.create())
        let targetCell = cell(3)

        XCTAssertTrue(registry.setTransform(try transform(1), for: entity))
        XCTAssertTrue(registry.setCellMembership(targetCell, for: entity))
        XCTAssertTrue(registry.setActivation(.active, for: entity))
        XCTAssertFalse(registry.setTransform(try transform(2), for: foreign))
        XCTAssertFalse(registry.setCellMembership(targetCell, for: foreign))
        XCTAssertFalse(registry.setActivation(.active, for: foreign))

        XCTAssertTrue(registry.destroy(entity))
        XCTAssertEqual(registry.activeEntities(in: targetCell).candidatesExamined, 0)
        let replacement = try XCTUnwrap(registry.create())
        XCTAssertEqual(replacement.slot, entity.slot)
        XCTAssertFalse(registry.setTransform(try transform(3), for: entity))
        XCTAssertFalse(registry.setCellMembership(targetCell, for: entity))
        XCTAssertFalse(registry.setActivation(.active, for: entity))
        XCTAssertFalse(registry.removeTransform(for: entity))
        XCTAssertFalse(registry.removeCellMembership(for: entity))
        XCTAssertFalse(registry.removeActivation(for: entity))
        XCTAssertTrue(registry.activeEntities(in: targetCell).activeEntities.isEmpty)

        XCTAssertTrue(registry.setCellMembership(targetCell, for: replacement))
        XCTAssertTrue(registry.setActivation(.active, for: replacement))
        XCTAssertEqual(registry.activeEntities(in: targetCell).candidatesExamined, 1)
        XCTAssertTrue(registry.activeEntities(in: targetCell).activeEntities.isEmpty)
        XCTAssertTrue(registry.setTransform(try transform(7), for: replacement))
        XCTAssertEqual(registry.activeEntities(in: targetCell).activeEntities.map { $0.entity }, [replacement])
    }

    func testStaleQueuedDestructionCannotRemoveReplacementCellEntry() throws {
        let registry = try XCTUnwrap(EntityRegistry(capacity: 1, maximumDeferredMutationCount: 1))
        let original = try XCTUnwrap(registry.create())
        let targetCell = cell(7)
        XCTAssertTrue(registry.setTransform(try transform(1), for: original))
        XCTAssertTrue(registry.setCellMembership(targetCell, for: original))
        XCTAssertTrue(registry.setActivation(.active, for: original))
        try registry.enqueueDestroy(original)
        XCTAssertEqual(registry.activeEntities(in: targetCell).activeEntities.map { $0.entity }, [original])

        XCTAssertTrue(registry.destroy(original))
        let replacement = try XCTUnwrap(registry.create())
        XCTAssertTrue(registry.setTransform(try transform(2), for: replacement))
        XCTAssertTrue(registry.setCellMembership(targetCell, for: replacement))
        XCTAssertTrue(registry.setActivation(.active, for: replacement))
        XCTAssertEqual(registry.applyDeferredMutations(), [.staleTarget])

        let query = registry.activeEntities(in: targetCell)
        XCTAssertEqual(query.candidatesExamined, 1)
        XCTAssertEqual(query.activeEntities.map { $0.entity }, [replacement])
        XCTAssertEqual(query.activeEntities.map { $0.transform.position.meters.x }, [2])
    }

    func testTenThousandRegisteredQueryVisitsOnlyTargetCellMembers() throws {
        let registry = try XCTUnwrap(EntityRegistry(capacity: EntityRegistry.maximumCapacity))
        let entities = try (0..<EntityRegistry.maximumCapacity).map { _ in
            try XCTUnwrap(registry.create())
        }
        let targetCell = cell(1)
        let otherCell = cell(2)
        let targetMemberCount = 128

        for (index, entity) in entities.enumerated() {
            XCTAssertTrue(registry.setCellMembership(index < targetMemberCount ? targetCell : otherCell,
                                                     for: entity))
        }
        for index in 0..<64 {
            XCTAssertTrue(registry.setTransform(try transform(Double(index)), for: entities[index]))
            let activation: EntityActivation = index.isMultiple(of: 4) ? .active : .dormant
            XCTAssertTrue(registry.setActivation(activation, for: entities[index]))
        }

        let result = registry.activeEntities(in: targetCell)
        XCTAssertEqual(registry.count, 10_000)
        XCTAssertEqual(result.candidatesExamined, targetMemberCount)
        XCTAssertEqual(result.activeEntities.count, 16)
        XCTAssertEqual(result.activeEntities.map { $0.entity.slot }, Array(stride(from: 0, to: 64, by: 4)))
    }

    func testSingleCellMembershipRemainsStableAcrossRepeatedTenThousandEntityChurn() throws {
        let capacity = EntityRegistry.maximumCapacity
        let registry = try XCTUnwrap(EntityRegistry(capacity: capacity))
        let cellID = cell(4)
        var entities = try (0..<capacity).map { _ in try XCTUnwrap(registry.create()) }
        for entity in entities {
            XCTAssertTrue(registry.setCellMembership(cellID, for: entity))
        }
        for index in stride(from: 1, to: 128, by: 2) {
            XCTAssertTrue(registry.setTransform(try transform(Double(index)), for: entities[index]))
            XCTAssertTrue(registry.setActivation(.active, for: entities[index]))
        }
        let expectedActiveSlots = Array(stride(from: 1, to: 128, by: 2))

        for _ in 0..<3 {
            let fullQuery = registry.activeEntities(in: cellID)
            XCTAssertEqual(fullQuery.candidatesExamined, capacity)
            XCTAssertEqual(fullQuery.activeEntities.map { $0.entity.slot }, expectedActiveSlots)

            for index in stride(from: 0, to: capacity, by: 2) {
                XCTAssertTrue(registry.destroy(entities[index]))
            }
            XCTAssertEqual(registry.activeEntities(in: cellID).candidatesExamined, capacity / 2)

            for index in stride(from: 0, to: capacity, by: 2).reversed() {
                let replacement = try XCTUnwrap(registry.create())
                XCTAssertEqual(replacement.slot, index)
                XCTAssertTrue(registry.setCellMembership(cellID, for: replacement))
                entities[index] = replacement
            }
        }

        let finalQuery = registry.activeEntities(in: cellID)
        XCTAssertEqual(finalQuery.candidatesExamined, capacity)
        XCTAssertEqual(finalQuery.activeEntities.map { $0.entity.slot }, expectedActiveSlots)
        XCTAssertEqual(registry.count, capacity)
    }
}
