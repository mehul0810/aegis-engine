@testable import AegisMetal
import simd
import XCTest

final class StreetMotionHistoryTests: XCTestCase {
    func testHistoryEyesReconstructPerspectiveCameraAndRejectInvalidEye() {
        let near: Float = 0.08, far: Float = 140, r = far / (near - far)
        let projection = simd_float4x4(columns: ([1, 0, 0, 0], [0, 1, 0, 0], [0, 0, r, -1], [0, 0, near * r, 0]))
        let view = simd_float4x4(columns: ([1, 0, 0, 0], [0, 1, 0, 0], [0, 0, 1, 0], [-10, -3, 5, 1]))
        let eyes = StreetHistoryEyes(current: [1, 2, 3, 1], previousViewProjection: projection * view)
        XCTAssertEqual(eyes.previous.x, 10, accuracy: 0.0001)
        XCTAssertEqual(eyes.previous.y, 3, accuracy: 0.0001)
        XCTAssertEqual(eyes.previous.z, -5, accuracy: 0.0001)
        XCTAssertEqual(eyes.previous.w, 1)
        XCTAssertEqual(StreetHistoryEyes(current: .zero, previousViewProjection: nil).previous, .zero)
        XCTAssertEqual(StreetHistoryEyes(current: .zero, previousViewProjection: matrix_identity_float4x4).previous, .zero)
        var invalid = matrix_identity_float4x4
        invalid[0][0] = .nan
        XCTAssertEqual(StreetHistoryEyes(current: .zero, previousViewProjection: invalid).previous, .zero)
    }

    func testHistoryAdvancesOnlyAfterExplicitCompletion() throws {
        var history = StreetMotionHistory()
        let a = try XCTUnwrap(history.prepare(matrix: matrix_identity_float4x4, width: 64, height: 32, cameraEpoch: 0))
        XCTAssertEqual(a.status, .noPrevious(.initial))
        XCTAssertNil(a.previousViewProjection)
        let uncommitted = try XCTUnwrap(history.prepare(matrix: matrix_identity_float4x4, width: 64, height: 32, cameraEpoch: 0))
        XCTAssertEqual(uncommitted.status, .noPrevious(.initial))
        history.complete(a, cameraEpoch: 0)
        var translated = matrix_identity_float4x4
        translated.columns.3.x = 0.5
        let b = try XCTUnwrap(history.prepare(matrix: translated, width: 64, height: 32, cameraEpoch: 0))
        XCTAssertEqual(b.status, .paired)
        XCTAssertEqual(b.previousViewProjection?.columns.3.x, 0)
        XCTAssertEqual(b.currentViewProjection.columns.3.x, 0.5)
    }

    func testCutsResizesAndCameraResetDiscardPreviousTransform() throws {
        var history = StreetMotionHistory()
        func frame(_ width: Int, _ height: Int, _ epoch: UInt64) throws -> StreetMotionFrame {
            try XCTUnwrap(history.prepare(matrix: matrix_identity_float4x4, width: width, height: height, cameraEpoch: epoch))
        }
        history.complete(try frame(64, 32, 1), cameraEpoch: 1)
        history.invalidate(.cameraCut)
        let cut = try frame(64, 32, 1)
        XCTAssertEqual(cut.status, .noPrevious(.cameraCut))
        history.complete(cut, cameraEpoch: 1)
        let resized = try frame(65, 32, 1)
        XCTAssertEqual(resized.status, .noPrevious(.resize))
        history.complete(resized, cameraEpoch: 1)
        let reset = try frame(65, 32, 2)
        XCTAssertEqual(reset.status, .noPrevious(.cameraReset))
        history.complete(reset, cameraEpoch: 2)
        let modeChange = try XCTUnwrap(history.prepare(matrix: matrix_identity_float4x4, width: 65, height: 32,
                                                       cameraEpoch: 2, driving: true))
        XCTAssertEqual(modeChange.status, .noPrevious(.cameraCut))
    }

    func testInvalidInputsFailClosedAndSizesAreBounded() throws {
        XCTAssertTrue(StreetMotionHistory.supports(width: 3840, height: 2160))
        XCTAssertTrue(StreetMotionHistory.supports(width: 3840, height: 2160, validateStaticHistory: true))
        XCTAssertTrue(StreetMotionHistory.supports(width: 4096, height: 2160, validateStaticHistory: true))
        for (width, height) in [(0, 1), (1, -1), (4097, 1), (1, 2161), (Int.max, Int.max)] {
            XCTAssertFalse(StreetMotionHistory.supports(width: width, height: height))
            XCTAssertFalse(StreetMotionHistory.supports(width: width, height: height, validateStaticHistory: true))
        }
        var history = StreetMotionHistory()
        let initial = try XCTUnwrap(history.prepare(matrix: matrix_identity_float4x4, width: 64, height: 64, cameraEpoch: 0))
        history.complete(initial, cameraEpoch: 0)
        var invalid = matrix_identity_float4x4
        invalid.columns.0.x = .nan
        XCTAssertNil(history.prepare(matrix: invalid, width: 64, height: 64, cameraEpoch: 0))
        let next = try XCTUnwrap(history.prepare(matrix: matrix_identity_float4x4, width: 64, height: 64, cameraEpoch: 0))
        XCTAssertEqual(next.status, .noPrevious(.invalidInput))
        XCTAssertNil(history.prepare(matrix: simd_float4x4(), width: 64, height: 64, cameraEpoch: 0))
    }
}
