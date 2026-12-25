import AegisCore
import simd
import XCTest

final class CharacterMotorTests: XCTestCase {
    func testClearanceBeforeStepAndAfterDescent() throws {
        let window = try XCTUnwrap(SkeletalBody.SwingWindow(duration: 12, liftOff: 1, touchdown: 11))
        let start = SIMD3<Float>(0, 0, 0)
        let end = SIMD3<Float>(0, 0.15, 0.40)
        for t in 0...12 {
            let up = try XCTUnwrap(window.footTarget(at: Double(t), from: start, to: end, clearanceMetres: 0.07))
            let down = try XCTUnwrap(window.footTarget(at: Double(12 - t), from: end, to: start, clearanceMetres: 0.07))
            XCTAssertLessThan(simd_distance(up, down), 1e-6)
            if t <= 1 { XCTAssertEqual(up, start) }
            if t >= 11 { XCTAssertEqual(up, end) }
            if t == 5 { XCTAssertEqual(up.y, 0.22, accuracy: 1e-6) }
            if up.z >= 0.10 { XCTAssertGreaterThanOrEqual(up.y, end.y) }
        }
        XCTAssertNil(window.footTarget(at: .nan, from: start, to: end, clearanceMetres: 0.01))
        XCTAssertNil(window.footTarget(at: 0, from: start, to: end, clearanceMetres: -1))
        XCTAssertNil(window.footTarget(at: 0, from: start, to: [.nan, 0, 0], clearanceMetres: 0))
    }

    func testPelvisDropPreservesLegReachAndRejectsInvalidTargets() throws {
        let hip = try XCTUnwrap(Skeleton.Transform(translation: [0, 1, 0]))
        let bone = try XCTUnwrap(Skeleton.Transform(translation: [0, -0.5, 0]))
        let rig = try XCTUnwrap(Skeleton(id: 1, joints: [
            .init(id: 1, parentIndex: nil, restLocal: hip),
            .init(id: 2, parentIndex: 0, restLocal: bone),
            .init(id: 3, parentIndex: 1, restLocal: bone)
        ], maximumJoints: 3))
        func drop(_ target: SIMD3<Float>, reserve: Float = 0) -> Float? {
            rig.requiredDrop(for: rig.restPose, tip: 2, target: target, reserve: reserve)
        }
        XCTAssertEqual(try XCTUnwrap(drop([0, 0, 0.6])), 0.2, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(drop(.zero, reserve: 0.03)), 0.03, accuracy: 1e-6)
        XCTAssertEqual(drop([0, 0.2, 0]), 0)
        XCTAssertNil(drop([0, 1.1, 0]))
        XCTAssertNil(drop([1.1, 0, 0]))
        XCTAssertNil(drop([0, .infinity, 0]))
        XCTAssertNil(drop(.zero, reserve: -1))
        XCTAssertNil(drop(.zero, reserve: 1))
    }
}
