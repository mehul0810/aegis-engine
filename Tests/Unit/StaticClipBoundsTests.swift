import AegisCore
import XCTest
import simd

final class StaticClipBoundsTests: XCTestCase {
    func testClipPlanesAndViews() {
        let box = StaticClipBounds(minimum: [-1,-1,0], maximum: [1,1,1])!
        for axis in 0..<3 {
            for sign: Float in [-1, 1] {
                var view = matrix_identity_float4x4
                view.columns.3[axis] = sign * (axis == 2 ? 1 : 2)
                XCTAssertFalse(box.outside(view))
                view.columns.3[axis] += sign * 0.1
                XCTAssertTrue(box.outside(view))
            }
        }
        var perspective = matrix_identity_float4x4
        perspective.columns.2.w = 1
        perspective.columns.3.w = -0.2
        perspective.columns.2.z = 0.1
        XCTAssertFalse(box.outside(perspective))
        perspective.columns.3.w = -2
        XCTAssertTrue(box.outside(perspective))
        perspective.columns.1.z = .nan
        XCTAssertFalse(box.outside(perspective))
        XCTAssertNil(StaticClipBounds(minimum: .zero, maximum: [-1,0,0]))
        XCTAssertNil(StaticClipBounds(minimum: .zero, maximum: [.infinity,0,0]))
    }
}
