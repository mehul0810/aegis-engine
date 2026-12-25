import AegisCore
import XCTest

final class NPCPerceptionBudgetTests: XCTestCase {
    func testSharedStimulusBudgetRejectsWholeTickWithoutApplying() throws {
        let initial = try XCTUnwrap(NPCDecision(memoryCapacity: 2, memoryTicks: 10,
            sightRadius: 8, cosHalfFOV: 0))
        var actors: [UInt64: NPCDecision] = [1: initial, 2: initial]
        var batch = NPCDecisionBatch()
        let cue = NPCDecision.Stimulus(id: 4, cell: [1, 0], visible: true, hearingRadius: 0, strength: 1)
        var applies = 0
        var checks = 0
        func step(_ budget: Int) throws -> NPCDecisionBatch.Report {
            try batch.advance(tick: 1, actors: &actors, maximumSearches: 0, maximumExpansions: 0,
                maximumStimuli: budget, input: { _ in
                    .init(observer: .zero, facing: [1, 0], stimuli: [cue], grid: nil)
                }, hasLineOfSight: { _, _, _ in checks += 1; return true },
                utility: { _, _, _ in 1 }, applying: { _ in applies += 1 })
        }
        XCTAssertThrowsError(try step(1)) {
            XCTAssertEqual($0 as? NPCDecisionBatch.BudgetFailure, .perceptionCapacity)
        }
        XCTAssertEqual(applies, 0)
        XCTAssertLessThanOrEqual(checks, 1)
        XCTAssertThrowsError(try batch.progress(actors: actors))
        checks = 0
        let accepted = try step(2)
        XCTAssertEqual(accepted.stimuli, 2)
        XCTAssertEqual(applies, 1)
        XCTAssertEqual(accepted.decisions.count, 2)
        XCTAssertEqual(try batch.progress(actors: actors).tick, 1)
    }
}
