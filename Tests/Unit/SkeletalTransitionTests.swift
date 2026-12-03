import AegisCore
import simd
import XCTest

final class SkeletalTransitionTests: XCTestCase {
    /// Two sparse clips on a three-joint chain. The tip inherits both animated joints.
    private func transitionFixture() throws -> (Skeleton, SkeletalClip, SkeletalClip) {
        let identity = try XCTUnwrap(Skeleton.Transform())
        let offset = try XCTUnwrap(Skeleton.Transform(translation: [1, 0, 0]))
        let rig = try XCTUnwrap(Skeleton(id: 14, joints: [
            .init(id: 10, parentIndex: nil, restLocal: identity),
            .init(id: 20, parentIndex: 0, restLocal: offset),
            .init(id: 30, parentIndex: 1, restLocal: offset)
        ], maximumJoints: 3))

        func clip(joint: Int, start: Skeleton.Transform, end: Skeleton.Transform) throws -> SkeletalClip {
            let track = SkeletalClip.Track(jointIndex: joint, keyframes: [
                .init(timeSeconds: 0, transform: start), .init(timeSeconds: 1, transform: end)
            ])
            return try XCTUnwrap(SkeletalClip(skeleton: rig, durationSeconds: 1, tracks: [track], maximumKeyframes: 2))
        }

        let extended = try XCTUnwrap(Skeleton.Transform(translation: [5, 0, 0]))
        // The negated quaternion represents the same +90° turn.
        let h = Float.pi / 4
        let turned = try XCTUnwrap(Skeleton.Transform(translation: [4, 0, 0],
                                                      rotationXYZW: [0, 0, -sin(h), -cos(h)], scale: [3, 1, 1]))
        return try (rig, clip(joint: 1, start: offset, end: extended), clip(joint: 0, start: identity, end: turned))
    }

    func testSparseClipTransitionThroughHierarchyAndSkinningPalette() throws {
        let (rig, reach, turn) = try transitionFixture()
        let a = try XCTUnwrap(reach.sample(at: 1.5, wrap: .loop))
        let b = try XCTUnwrap(turn.sample(at: 2, wrap: .clamp))
        XCTAssertEqual(rig.blendedPose(from: a, to: b, weight: 0)?.locals, a.locals)
        XCTAssertEqual(rig.blendedPose(from: a, to: b, weight: 1)?.locals, b.locals)

        let pose = try XCTUnwrap(rig.blendedPose(from: a, to: b, weight: 0.5))
        XCTAssertEqual(pose.skeletonID, rig.id)
        XCTAssertEqual(pose.locals[2], rig.joints[2].restLocal)
        // Midpoint: root translates 2 m, scales X by 2 and turns +45°.
        // The child is 2 m along local X and the tip is another metre along X.
        let globals = try XCTUnwrap(rig.globalMatrices(for: pose))
        let tip = globals[2].columns.3
        XCTAssertEqual(tip.x, 2 + 3 * sqrt(2), accuracy: 0.00001)
        XCTAssertEqual(tip.y, 3 * sqrt(2), accuracy: 0.00001)
        let palette = try XCTUnwrap(rig.skinningMatrices(for: pose))
        let vertex = palette[2] * SIMD4<Float>(3, 0, 0, 1) // one metre past the bind tip
        XCTAssertEqual(vertex.x, 2 + 4 * sqrt(2), accuracy: 0.00001)
        XCTAssertEqual(vertex.y, 4 * sqrt(2), accuracy: 0.00001)
        XCTAssertEqual(vertex.z, 0, accuracy: 0.00001)
        XCTAssertEqual(vertex.w, 1)

        _ = rig.blendedPose(from: b, to: a, weight: 0.25)
        XCTAssertEqual(rig.blendedPose(from: a, to: b, weight: 0.5)?.locals, pose.locals)
    }

    func testRejectsInvalidWeightsAndIncompatibleEndpoints() throws {
        let (rig, _, _) = try transitionFixture()
        let pose = rig.restPose
        for weight: Float in [-0.01, 1.01, .nan, .infinity, -.infinity] {
            XCTAssertNil(rig.blendedPose(from: pose, to: pose, weight: weight))
        }
        let foreign = try XCTUnwrap(Skeleton(id: 15, joints: rig.joints, maximumJoints: 3))
        let shorter = try XCTUnwrap(Skeleton(id: rig.id, joints: [rig.joints[0]], maximumJoints: 1))
        for invalid in [foreign.restPose, shorter.restPose] {
            for weight: Float in [0, 0.5, 1] {
                XCTAssertNil(rig.blendedPose(from: pose, to: invalid, weight: weight))
                XCTAssertNil(rig.blendedPose(from: invalid, to: pose, weight: weight))
            }
        }
    }

    func testFiniteExtremeTranslationsAndPositiveScaleSurviveInterpolation() throws {
        let (rig, _, _) = try transitionFixture()
        let scale = SIMD3<Float>(Float.leastNonzeroMagnitude, 1, 1)
        func pose(_ x: Float) throws -> Skeleton.Pose {
            var locals = rig.restPose.locals
            locals[0] = try XCTUnwrap(Skeleton.Transform(translation: [x, 0, 0], scale: scale))
            return try XCTUnwrap(rig.pose(localTransforms: locals))
        }
        let a = try pose(-.greatestFiniteMagnitude)
        let b = try pose(.greatestFiniteMagnitude)
        let midpoint = try XCTUnwrap(rig.blendedPose(from: a, to: b, weight: 0.5))
        XCTAssertEqual(midpoint.locals[0].translation, .zero)
        XCTAssertEqual(midpoint.locals[0].scale, scale)
    }
}
