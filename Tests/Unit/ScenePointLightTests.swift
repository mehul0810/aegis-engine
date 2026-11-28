import AegisCore
import XCTest

final class ScenePointLightTests: XCTestCase {
    func testRejectsInvalidRangeColorOrRegion() {
        let room = Bounds([0, 0], [8, 8])
        func light(_ position: SIMD3<Float>, _ color: SIMD3<Float>, _ range: Float,
                   _ intensity: Float, room: Bounds = Bounds([0,0], [8,8])) -> ScenePointLight? {
            ScenePointLight(position: position, linearColor: color, range: range, intensity: intensity, region: room)
        }
        XCTAssertNotNil(light([4,3,4], [1,0.6,0.3], 6, 4, room: room))
        XCTAssertNil(light([9,3,4], [1,0.6,0.3], 6, 4))
        XCTAssertNil(light([4,3,4], [1,0.6,.nan], 6, 4))
        XCTAssertNil(light([4,3,4], [1,0.6,0.3], .infinity, 4))
        XCTAssertNil(light([4,3,4], [1,0.6,0.3], 6, 9))
        XCTAssertNil(light([4,3,4], [1,0.6,0.3], 6, 4, room: Bounds([4,4], [4,8])))
    }
}
