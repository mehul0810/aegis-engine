import AegisCore
import Foundation
import XCTest

final class GameplayTriggerTests: XCTestCase {
    private func flow() throws -> GameplayCompositionV1 {
        try .init(version: 1, actions: [.init(id: 1), .init(id: 2)], machines: [
            .init(id: 1, states: [1, 2], start: 1, rules: [
                .init(from: 1, input: 1, to: 2, action: 1),
                .init(from: 2, input: 2, to: 1, action: 2)
            ]),
            .init(id: 2, states: [1, 2], start: 1, rules: [
                .init(from: 1, input: 1, to: 2, action: 1),
                .init(from: 2, input: 2, to: 1, action: 2)
            ])
        ])
    }

    private func triggers() throws -> GameplayTrigger {
        try .init(definitions: [
            .init(id: 2, machine: 2, onEnter: 1, onExit: 2),
            .init(id: 1, machine: 1, onEnter: 1, onExit: 2)
        ])
    }

    func testTriggerEdgesOrderAndNoRepeatedDispatch() throws {
        var composition = try flow()
        var tracker = try triggers()
        let both = [GameplayTrigger.Observation(trigger: 2, occupied: true),
                    .init(trigger: 1, occupied: true)]
        let enter = try tracker.advance(tick: 1, observations: both, composition: &composition, expectedRevision: 0)
        XCTAssertEqual(enter.map(\.machine), [1, 2])
        XCTAssertEqual(enter.map(\.action), [1, 1])
        XCTAssertTrue(try tracker.advance(tick: 2, observations: both, composition: &composition,
            expectedRevision: 1).isEmpty)
        XCTAssertThrowsError(try tracker.advance(tick: 2, observations: both, composition: &composition,
            expectedRevision: 1))
        let exit = try tracker.advance(tick: 3, observations: [.init(trigger: 1, occupied: false),
            .init(trigger: 2, occupied: true)], composition: &composition, expectedRevision: 1)
        XCTAssertEqual(exit.map(\.machine), [1])
        XCTAssertEqual(exit.map(\.action), [2])
    }

    func testMissingOrRejectedTransitionPreservesBothOwners() throws {
        var composition = try flow()
        var tracker = try triggers()
        // Simulate a consumer's independent state change so machine 2 rejects entry.
        _ = try composition.advance([.init(machine: 2, value: 1)], expectedRevision: 0)
        XCTAssertThrowsError(try tracker.advance(tick: 1, observations: [.init(trigger: 1, occupied: true)],
            composition: &composition, expectedRevision: 1))
        let both = [GameplayTrigger.Observation(trigger: 1, occupied: true), .init(trigger: 2, occupied: true)]
        XCTAssertThrowsError(try tracker.advance(tick: 1, observations: both,
            composition: &composition, expectedRevision: 1))
        XCTAssertEqual(composition.state(of: 1), 1)
        XCTAssertEqual(composition.revision, 1)
        // Reconcile the second machine and safely retry the original tick.
        _ = try composition.advance([.init(machine: 2, value: 2)], expectedRevision: 1)
        XCTAssertEqual(try tracker.advance(tick: 1, observations: both,
            composition: &composition, expectedRevision: 2).map(\.machine), [1, 2])
    }

    func testCheckpointDoesNotReenterOccupiedTriggersAfterRestart() throws {
        var composition = try flow()
        var tracker = try triggers()
        let both = [GameplayTrigger.Observation(trigger: 1, occupied: true),
                    .init(trigger: 2, occupied: true)]
        _ = try tracker.advance(tick: 12, observations: both, composition: &composition, expectedRevision: 0)
        let bytes = try tracker.checkpoint(definitionRevision: 9)
        var restored = try triggers()
        XCTAssertThrowsError(try restored.restoreCheckpoint(bytes, definitionRevision: 10))
        var malformed = bytes
        malformed[malformed.count - 1] = 2
        XCTAssertThrowsError(try restored.restoreCheckpoint(malformed, definitionRevision: 9))
        XCTAssertThrowsError(try restored.restoreCheckpoint(Data(bytes.dropLast()), definitionRevision: 9))
        try restored.restoreCheckpoint(bytes, definitionRevision: 9)
        XCTAssertThrowsError(try restored.restoreCheckpoint(bytes, definitionRevision: 9))
        XCTAssertThrowsError(try restored.advance(tick: 12, observations: both,
            composition: &composition, expectedRevision: 1))
        XCTAssertTrue(try restored.advance(tick: 13, observations: both,
            composition: &composition, expectedRevision: 1).isEmpty)
        XCTAssertEqual(try restored.advance(tick: 14, observations: [
            .init(trigger: 1, occupied: false), .init(trigger: 2, occupied: true)],
            composition: &composition, expectedRevision: 1).map(\.action), [2])
    }
}
