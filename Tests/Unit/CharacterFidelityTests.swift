import AegisCore
import XCTest

final class CharacterFidelityTests: XCTestCase {
    func testProtectsInteractionAndRejectsInvalidObservations() throws {
        XCTAssertNil(CharacterFidelity(closeMetres: 2, farMetres: 1))
        let policy = try XCTUnwrap(CharacterFidelity(closeMetres: 2, farMetres: 8))
        func choose(_ r: Double, visible: Bool, critical: Bool) -> CharacterFidelity.Tier? {
            let actor = SimulationRelevance(id: 4, critical: critical, visible: visible,
                distance: r, predictedDistance: r, lastDetailTick: nil)
            return policy.sample(actor, tick: 1, lastTick: 3, load: .constrained)?.tier
        }
        XCTAssertNil(choose(.nan, visible: true, critical: true))
        XCTAssertEqual(choose(100, visible: false, critical: true), .hero)
        XCTAssertEqual(choose(100, visible: false, critical: false), .dormant)
        XCTAssertEqual(choose(1, visible: true, critical: false), .distant)
    }

    func testBracketsAndCutDoNotChangeAuthoritativeTime() throws {
        let p = try XCTUnwrap(CharacterFidelity(closeMetres: 2, farMetres: 8))
        let actor = SimulationRelevance(id: 2, critical: false, visible: true, distance: 10,
                                        predictedDistance: 7, lastDetailTick: nil)
        for i in UInt64(0)...95 {
            let sample = try XCTUnwrap(p.sample(actor, tick: i, lastTick: 95, load: .full))
            XCTAssertEqual(sample.tier, .nearby)
            XCTAssertEqual(Float(sample.firstTick) + sample.blend * Float(sample.lastTick - sample.firstTick), Float(i))
            XCTAssertLessThanOrEqual(sample.lastTick, 95)
            XCTAssertEqual(p.sample(actor, tick: i, lastTick: 95, load: .constrained, cut: true)?.firstTick, i)
        }
        XCTAssertNil(p.sample(actor, tick: 96, lastTick: 95, load: .full))
        XCTAssertEqual(p.sample(actor, tick: .max, lastTick: .max, load: .constrained)?.lastTick, UInt64.max)
    }
}
