import AegisAssets
import AegisCore
import Foundation
import XCTest

final class GameplayCompositionTests: XCTestCase {
    typealias Composition = GameplayCompositionV1

    // Consumer-owned example: open a room door, then request its light.
    private let room = """
    {"schemaVersion":1,"actions":[{"id":10},{"id":20,"provider":5}],
    "machines":[
      {"id":1,"states":[1,2],"start":1,"rules":[{"from":1,"input":1,"to":2,"action":10}]},
      {"id":2,"states":[1,2],"start":1,"rules":[{"from":1,"input":1,"to":2,"action":20,"provider":5}]}
    ]}
    """

    // Separate local workflow: mark a task started, then completed.
    private let workshop = """
    {"schemaVersion":1,"actions":[{"id":30},{"id":31}],
    "machines":[{"id":6,"states":[1,2,3],"start":1,
      "rules":[{"from":1,"input":1,"to":2,"action":30},{"from":2,"input":2,"to":3,"action":31}]}]}
    """

    private let enter: [Composition.Input] = [.init(machine: 1, value: 1), .init(machine: 2, value: 1)]

    func testMissingProviderFailsEntireBatchAndRetryCommitsInOrder() throws {
        var flow = try GameplayCompositionDocument.decode(Data(room.utf8))
        XCTAssertThrowsError(try flow.advance(enter, expectedRevision: 0)) {
            XCTAssertEqual($0 as? Composition.Failure,
                           .inputRejected(index: 1, machine: 2, reason: .providerUnavailable(5)))
        }
        XCTAssertEqual(flow.revision, 0)
        XCTAssertEqual(flow.states().map { $0.state }, [1,1])
        let lease = try flow.installProvider(5, expectedRevision: 0)
        let plan = try flow.prepare(enter, expectedRevision: 1)
        XCTAssertEqual(flow.states().map { $0.state }, [1,1])
        XCTAssertEqual(plan.directives.map(\.action), [10,20])
        XCTAssertNil(plan.directives[0].providerLease)
        XCTAssertEqual(plan.directives[1].providerLease, lease)
        let accepted = try flow.commit(plan)
        XCTAssertEqual(accepted.map(\.resultingState), [2,2])
        XCTAssertEqual(flow.states().map { $0.state }, [2,2])
        XCTAssertThrowsError(try flow.commit(plan)) {
            XCTAssertEqual($0 as? Composition.Failure, .staleRevision)
        }
        XCTAssertEqual(flow.revision, 2)
    }

    func testProviderReinstallInvalidatesPreviewAndPreviousLease() throws {
        var flow = try GameplayCompositionDocument.decode(Data(room.utf8))
        let first = try flow.installProvider(5, expectedRevision: 0)
        let oldPlan = try flow.prepare(enter, expectedRevision: 1)
        try flow.removeProvider(first, expectedRevision: 1)
        XCTAssertFalse(flow.isCurrent(first))
        let next = try flow.installProvider(5, expectedRevision: 2)
        XCTAssertNotEqual(first, next)
        XCTAssertTrue(flow.isCurrent(next))
        XCTAssertThrowsError(try flow.removeProvider(first, expectedRevision: 3)) {
            XCTAssertEqual($0 as? Composition.Failure, .staleLease)
        }
        XCTAssertThrowsError(try flow.commit(oldPlan))
        XCTAssertEqual(flow.states().map { $0.state }, [1,1])
        let accepted = try flow.advance(enter, expectedRevision: 3)
        XCTAssertEqual(accepted[1].providerLease, next)
        flow.close()
        XCTAssertEqual(flow.activeProviderCount, 0)
        XCTAssertEqual(flow.logicalRuleBytes, 0)
        XCTAssertFalse(flow.isCurrent(next))
        XCTAssertThrowsError(try flow.advance(enter, expectedRevision: flow.revision)) {
            XCTAssertEqual($0 as? Composition.Failure, .closed)
        }
    }

    func testSeparateWorkshopFixtureAndForeignPlanRejection() throws {
        var workflow = try GameplayCompositionDocument.decode(Data(workshop.utf8))
        var another = try GameplayCompositionDocument.decode(Data(workshop.utf8))
        let plan = try workflow.prepare([.init(machine: 6, value: 1), .init(machine: 6, value: 2)], expectedRevision: 0)
        XCTAssertThrowsError(try another.commit(plan)) {
            XCTAssertEqual($0 as? Composition.Failure, .wrongOwner)
        }
        XCTAssertEqual(another.state(of: 6), 1)
        let directives = try workflow.commit(plan)
        XCTAssertEqual(directives.map(\.action), [30,31])
        XCTAssertEqual(directives.map(\.previousState), [1,2])
        XCTAssertEqual(workflow.state(of: 6), 3)
        XCTAssertThrowsError(try another.advance([.init(machine: 6, value: 1), .init(machine: 7, value: 1)],
                                                  expectedRevision: 0))
        XCTAssertEqual(another.state(of: 6), 1)
    }

    func testDataOnlyDefinitionAndDiagnostics() throws {
        let unknownField = room.replacingOccurrences(of: "{\"id\":10}", with: "{\"id\":10,\"script\":\"invalid\"}")
        XCTAssertThrowsError(try GameplayCompositionDocument.decode(Data(unknownField.utf8))) {
            XCTAssertEqual($0 as? GameplayCompositionDocument.Failure, .malformed(field: "$.actions[0].script"))
        }
        let inconsistentProvider = room.replacingOccurrences(of: "\"action\":20,\"provider\":5", with: "\"action\":20")
        XCTAssertThrowsError(try GameplayCompositionDocument.decode(Data(inconsistentProvider.utf8))) {
            XCTAssertEqual($0 as? GameplayCompositionDocument.Failure,
                           .invalidDefinition(.invalidActionReference(machine: 2, rule: 0)))
        }
        let unknownVersion = room.replacingOccurrences(of: "\"schemaVersion\":1", with: "\"schemaVersion\":2")
        XCTAssertThrowsError(try GameplayCompositionDocument.decode(Data(unknownVersion.utf8))) {
            XCTAssertEqual($0 as? GameplayCompositionDocument.Failure, .invalidDefinition(.unsupportedVersion(2)))
        }
        let invalidState = workshop.replacingOccurrences(of: "\"to\":3", with: "\"to\":99")
        XCTAssertThrowsError(try GameplayCompositionDocument.decode(Data(invalidState.utf8))) {
            XCTAssertEqual($0 as? GameplayCompositionDocument.Failure,
                           .invalidDefinition(.invalidRules(machine: 6, reason: .invalidReference(1))))
        }
        XCTAssertThrowsError(try GameplayCompositionDocument.decode(Data(repeating: 0,
            count: GameplayCompositionDocument.maximumEncodedBytes + 1))) {
            XCTAssertEqual($0 as? GameplayCompositionDocument.Failure, .tooLarge)
        }
        let flow = try GameplayCompositionDocument.decode(Data(room.utf8))
        XCTAssertThrowsError(try flow.prepare(Array(repeating: enter[0], count: 65), expectedRevision: 0))
    }

    func testDuplicateMemberNamesIncludingEscapesAreRejectedBeforeDecode() throws {
        let duplicateRoot = room.replacingOccurrences(of: "\"schemaVersion\":1",
            with: "\"schemaVersion\":1,\"schemaVersion\":2")
        XCTAssertThrowsError(try GameplayCompositionDocument.decode(Data(duplicateRoot.utf8))) {
            XCTAssertEqual($0 as? GameplayCompositionDocument.Failure, .duplicateField(name: "schemaVersion"))
        }
        let escaped = room.replacingOccurrences(of: "{\"id\":10}", with: "{\"id\":10,\"\\u0069d\":11}")
        XCTAssertThrowsError(try GameplayCompositionDocument.decode(Data(escaped.utf8))) {
            XCTAssertEqual($0 as? GameplayCompositionDocument.Failure, .duplicateField(name: "id"))
        }
        let duplicateRule = room.replacingOccurrences(of: "\"action\":20,\"provider\":5",
            with: "\"action\":20,\"provider\":5,\"provider\":6")
        XCTAssertThrowsError(try GameplayCompositionDocument.decode(Data(duplicateRule.utf8))) {
            XCTAssertEqual($0 as? GameplayCompositionDocument.Failure, .duplicateField(name: "provider"))
        }
        // Distinct objects may legally share a member name; this fixture
        // contains repeated "id", "from", "input", etc. across objects.
        XCTAssertNoThrow(try GameplayCompositionDocument.decode(Data(room.utf8)))
        // Quotes and structural characters inside strings must not be
        // mistaken for members or delimiters (typed decoding still rejects).
        let fake = room.replacingOccurrences(of: "{\"id\":10}",
            with: "{\"id\":10,\"note\":\"{\\\"id\\\":1}\"}")
        XCTAssertThrowsError(try GameplayCompositionDocument.decode(Data(fake.utf8))) {
            XCTAssertEqual($0 as? GameplayCompositionDocument.Failure, .malformed(field: "$.actions[0].note"))
        }
    }


    func testCheckpointRestoresStateWithoutProvidersOrReplayedEffects() throws {
        var source = try GameplayCompositionDocument.decode(Data(room.utf8))
        let lease = try source.installProvider(5, expectedRevision: 0)
        _ = try source.advance(enter, expectedRevision: 1)
        let bytes = try source.checkpoint(definitionRevision: 7)
        var fresh = try GameplayCompositionDocument.decode(Data(room.utf8))
        let oldPlan = try fresh.prepare([enter[0]], expectedRevision: 0)
        XCTAssertThrowsError(try fresh.restoreCheckpoint(bytes, definitionRevision: 8))
        XCTAssertThrowsError(try fresh.restoreCheckpoint(Data(bytes.dropLast()), definitionRevision: 7))
        var badState = bytes
        badState[badState.count - 1] = 99
        XCTAssertThrowsError(try fresh.restoreCheckpoint(badState, definitionRevision: 7))
        XCTAssertEqual(fresh.states().map { $0.state }, [1, 1])
        XCTAssertEqual(fresh.revision, 0)
        try fresh.restoreCheckpoint(bytes, definitionRevision: 7)
        XCTAssertEqual(fresh.states().map { $0.state }, [2, 2])
        XCTAssertEqual(fresh.revision, 3)
        XCTAssertEqual(fresh.activeProviderCount, 0)
        XCTAssertFalse(fresh.isCurrent(lease))
        XCTAssertThrowsError(try fresh.commit(oldPlan))
        XCTAssertThrowsError(try fresh.restoreCheckpoint(bytes, definitionRevision: 7))
        let replacementLease = try fresh.installProvider(5, expectedRevision: 3)
        XCTAssertNotEqual(replacementLease, lease)
    }
}
