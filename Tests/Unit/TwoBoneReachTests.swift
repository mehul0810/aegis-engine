import AegisCore
import XCTest
import simd

final class TwoBoneReachTests: XCTestCase {
    func testReachUsesPreferredBendAndKeepsSegmentLengths() throws {
        let root: SIMD3<Float> = [1, 2, 3]
        let joint: SIMD3<Float> = [1, 1.65, 3.2]
        let tip: SIMD3<Float> = [1, 1.3, 3]
        let target: SIMD3<Float> = [1.08, 1.64, 3.1]
        let pose = try XCTUnwrap(TwoBoneReach.solve(
            root: root, joint: joint, tip: tip, target: target, bendDirection: [0, 0, 1]))
        XCTAssertEqual(simd_distance(pose.tip, target), 0, accuracy: 0.000_001)
        XCTAssertEqual(simd_distance(root, pose.joint), simd_distance(root, joint), accuracy: 0.000_001)
        XCTAssertEqual(simd_distance(pose.joint, pose.tip), simd_distance(joint, tip), accuracy: 0.000_001)
        XCTAssertGreaterThan(pose.joint.z, target.z)
        let reverse = try XCTUnwrap(TwoBoneReach.solve(
            root: root, joint: joint, tip: tip, target: target, bendDirection: [0, 0, -1]))
        XCTAssertLessThan(reverse.joint.z, target.z)
    }

    func testClampsTooNearAndTooFarTargetsAndHandlesStraightChain() throws {
        let root = SIMD3<Float>.zero
        let joint: SIMD3<Float> = [0, -0.3, 0]
        let tip: SIMD3<Float> = [0, -0.7, 0]
        for (target, expected) in [(SIMD3<Float>(0, -3, 0), Float(0.7)), (.zero, 0.1), ([0, -0.5, 0], 0.5)] {
            let pose = try XCTUnwrap(TwoBoneReach.solve(
                root: root, joint: joint, tip: tip, target: target, bendDirection: [0, 0, 1]))
            XCTAssertEqual(simd_length(pose.tip), expected, accuracy: 0.000_001)
            XCTAssertEqual(simd_length(pose.joint), 0.3, accuracy: 0.000_001)
            XCTAssertEqual(simd_distance(pose.joint, pose.tip), 0.4, accuracy: 0.000_001)
        }
    }

    func testRejectsNonFiniteAndDegenerateInput() {
        XCTAssertNil(TwoBoneReach.solve(root: .zero, joint: .zero, tip: [0, 1, 0],
                                       target: [0, 1, 0], bendDirection: [0, 0, 1]))
        XCTAssertNil(TwoBoneReach.solve(root: .zero, joint: [0, 1, 0], tip: [0, 2, 0],
                                       target: [.infinity, 1, 0], bendDirection: [0, 0, 1]))
    }
}
