import AegisCore
import XCTest

final class EyelidResponseTests: XCTestCase {
    func testPitchAndSmileYieldToClosureAndRecover() throws {
        let clip = try XCTUnwrap(FacialPerformance(expressions: [
            .init(tick: 0), .init(tick: 1, smile: 1), .init(tick: 2, blink: 1, smile: 1),
            .init(tick: 3)
        ], visemes: [], maximumKeys: 4))
        let neutral = try XCTUnwrap(clip.sample(at: 0))
        XCTAssertNil(neutral.eyelidTravel(pitchRadians: .nan))
        XCTAssertNil(neutral.eyelidTravel(pitchRadians: 2))
        XCTAssertEqual(neutral.eyelidTravel(pitchRadians: -0.4)?.upper, 0.32)
        XCTAssertEqual(neutral.eyelidTravel(pitchRadians: 0.4)?.lower, 0.12)
        XCTAssertEqual(try XCTUnwrap(clip.sample(at: 1)).eyelidTravel(pitchRadians: 0)?.lower, 0.14)
        for pitch: Float in [-1, 0, 1] {
            let closed = try XCTUnwrap(try XCTUnwrap(clip.sample(at: 2)).eyelidTravel(pitchRadians: pitch))
            XCTAssertEqual(closed.upper, 1)
            XCTAssertEqual(closed.lower, 1)
        }
        XCTAssertEqual(try XCTUnwrap(clip.sample(at: 3)), neutral)
    }
}
