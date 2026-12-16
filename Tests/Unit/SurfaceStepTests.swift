import AegisCore
import XCTest

final class SurfaceStepTests: XCTestCase {
    func testReplayAndContactIdentity() throws {
        func run() throws -> [SurfaceStep.Cue] {
            var steps = SurfaceStep(seed: 19)
            func hit(_ id: UInt64, _ surface: SurfaceStep.Material?, _ action: SurfaceStep.Action,
                     grounded: Bool = true, force: Float = 1) -> SurfaceStep.Cue? {
                steps.contact(id:id, grounded:grounded, at:[Float(id),2], heading:0,
                    material:surface, wetness:0, force:force, footwear:id == 1 ? .soft : .hard,
                    action:action, optionalVoice:false)
            }
            XCTAssertNil(hit(1, nil, .walk, grounded:false))
            XCTAssertNil(hit(1, nil, .walk, force:.nan))
            let dry = try XCTUnwrap(hit(1,nil,.walk))
            XCTAssertEqual(dry.material,.stone)
            XCTAssertEqual(dry.rustle,0)
            let water = try XCTUnwrap(hit(2,.shallowWater,.run))
            XCTAssertEqual(water.wetness,1)
            XCTAssertTrue(steps.trail.marks.isEmpty)
            XCTAssertNil(hit(3,.timber,.land,grounded:false))
            let floor = try XCTUnwrap(hit(3,.timber,.land))
            XCTAssertNil(hit(3,.timber,.land))
            let mark = try XCTUnwrap(steps.trail.marks.first)
            XCTAssertEqual(mark.contactID,floor.id)
            XCTAssertEqual(mark.center,floor.center)
            let slide = try XCTUnwrap(hit(4,.stone,.slide))
            XCTAssertLessThan(slide.wetness,floor.wetness)
            XCTAssertEqual(steps.trail.marks.count,2)
            XCTAssertTrue(steps.advance(seconds:80))
            XCTAssertTrue(steps.trail.marks.isEmpty)
            return [dry,water,floor,slide]
        }
        let cues = try run()
        XCTAssertEqual(cues,try run())
        XCTAssertEqual(Set(cues.map(\.variant)).count,4)
    }
}
