import AegisCore
import simd
import XCTest

final class PlanarReflectionViewTests: XCTestCase {
    func testReceiverProjectionAndMirroredPerspectiveAgree() throws {
        let projection = simd_float4x4(columns: (
            [1.4, 0, 0, 0], [0, 1.9, 0, 0], [0, 0, -1.001, -1], [0, 0, -0.1, 0]
        ))
        var view = matrix_identity_float4x4
        view.columns.3 = [0, -2, 0, 1]
        let camera = projection * view
        let mirror = try XCTUnwrap(PlanarReflectionView(
            viewProjection: camera, eye: [0, 2, 0], pointOnPlane: [0, 0.25, 0],
            normal: [0, 1, 0], clipOffset: 0.01
        ))
        XCTAssertEqual(mirror.eye, [0, -1.5, 0])
        let receiver: SIMD4<Float> = [1, 0.25, -4, 1]
        let object: SIMD4<Float> = [1, 1.3, -4, 1]
        let flippedObject: SIMD4<Float> = [1, -0.8, -4, 1]
        assertClose(mirror.viewProjection * receiver, camera * receiver)
        assertClose(mirror.viewProjection * object, camera * flippedObject)
        assertClose(mirror.inverseViewProjection * (mirror.viewProjection * object), object)
        XCTAssertLessThan(simd_dot(mirror.clipPlane, receiver), 0)
        XCTAssertGreaterThan(simd_dot(mirror.clipPlane, object), 0)
    }

    func testInclinedPlaneAndNonUnitNormal() throws {
        let mirror = try XCTUnwrap(PlanarReflectionView(
            viewProjection: matrix_identity_float4x4, eye: [1, 1, 3],
            pointOnPlane: [0, 0, 0], normal: [Float.greatestFiniteMagnitude, Float.greatestFiniteMagnitude, 0]
        ))
        assertClose(SIMD4(mirror.eye, 1), [-1, -1, 3, 1])
        assertClose(mirror.viewProjection * SIMD4<Float>(1, -1, 2, 1), [1, -1, 2, 1])
        XCTAssertEqual(simd_length(SIMD3(mirror.clipPlane.x, mirror.clipPlane.y, mirror.clipPlane.z)),
                       1, accuracy: 0.00001)
        XCTAssertLessThan(simd_determinant(mirror.viewProjection), 0)
    }

    func testInvalidInputsAreRejected() {
        let camera = matrix_identity_float4x4
        XCTAssertNil(PlanarReflectionView(viewProjection: camera, eye: [0, -1, 0],
                                          pointOnPlane: .zero, normal: [0, 1, 0]))
        XCTAssertNil(PlanarReflectionView(viewProjection: camera, eye: [0, 1, 0],
                                          pointOnPlane: .zero, normal: [0, 1, 0], clipOffset: 1))
        XCTAssertNil(PlanarReflectionView(viewProjection: camera, eye: [0, 1, 0],
                                          pointOnPlane: .zero, normal: .zero))
        XCTAssertNil(PlanarReflectionView(viewProjection: camera, eye: [0, 1, 0],
                                          pointOnPlane: [.infinity, 0, 0], normal: [0, 1, 0]))
        XCTAssertNil(PlanarReflectionView(viewProjection: simd_float4x4(diagonal: .zero), eye: [0, 1, 0],
                                          pointOnPlane: .zero, normal: [0, 1, 0]))
    }

    private func assertClose(_ actual: SIMD4<Float>, _ expected: SIMD4<Float>,
                             file: StaticString = #filePath, line: UInt = #line) {
        for lane in 0..<4 {
            XCTAssertEqual(actual[lane], expected[lane], accuracy: 0.00001, file: file, line: line)
        }
    }
}
