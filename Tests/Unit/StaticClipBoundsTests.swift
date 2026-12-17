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

extension StaticClipBoundsTests {
    func testCorrelatedPlanesAndCancellation() throws {
        var m = matrix_identity_float4x4
        m.columns.0.w = 1
        m.columns.3.x = 2
        let box = try XCTUnwrap(StaticClipBounds(minimum: [0,0,0], maximum: [10,1,1]))
        XCTAssertFalse(box.outside(m))
        XCTAssertTrue(try XCTUnwrap(StaticClipPlanes(worldToClip: m)).excludes(box))
        m.columns.3.x = 1
        XCTAssertFalse(try XCTUnwrap(StaticClipPlanes(worldToClip: m)).excludes(box))
        m.columns.0.x = 1e8
        m.columns.0.w = 1e8
        m.columns.3.x = 2
        XCTAssertFalse(try XCTUnwrap(StaticClipPlanes(worldToClip: m)).excludes(box))
        m.columns.1.y = .infinity
        XCTAssertNil(StaticClipPlanes(worldToClip: m))
    }

    func testSubnormalInputsFailOpen() throws {
        var m = matrix_identity_float4x4
        m.columns.3.x = 1
        m.columns.0.x = Float.leastNonzeroMagnitude * 1e6
        XCTAssertNil(StaticClipPlanes(worldToClip: m))
        m.columns.0.x = 1e38
        let point = SIMD3<Float>(Float.leastNormalMagnitude / 2, 0, 0)
        let box = try XCTUnwrap(StaticClipBounds(minimum: point, maximum: point))
        XCTAssertFalse(try XCTUnwrap(StaticClipPlanes(worldToClip: m)).excludes(box))
    }

    func testPlaneRejectionsHaveACommonOutsidePlane() throws {
        for i in 0..<200 {
            let t = Float(i) / 13
            var m = matrix_identity_float4x4
            m.columns.0 = [cos(t), 0, sin(t), sin(t)]
            m.columns.2 = [-sin(t), 0, cos(t), cos(t)]
            m.columns.3 = [sin(t*2)*3, cos(t)*2, sin(t)*2, 1]
            let box = try XCTUnwrap(StaticClipBounds(minimum: [-1,-1,0], maximum: [1,1,2]))
            let points = (0..<8).map { j in
                m * SIMD4<Float>(j & 1 == 0 ? -1 : 1, j & 2 == 0 ? -1 : 1, j & 4 == 0 ? 0 : 2, 1)
            }
            let planes = try XCTUnwrap(StaticClipPlanes(worldToClip: m))
            if planes.excludes(box) {
                XCTAssertTrue(points.allSatisfy { $0.x > $0.w } || points.allSatisfy { $0.x < -$0.w }
                    || points.allSatisfy { $0.y > $0.w } || points.allSatisfy { $0.y < -$0.w }
                    || points.allSatisfy { $0.z > $0.w } || points.allSatisfy { $0.z < 0 })
            }
        }
    }
}
