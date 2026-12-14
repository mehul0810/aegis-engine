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

extension SkeletalTransitionTests {
    func testPlaybackBudgetInterruptionAndReset() throws {
        let (rig, a, b) = try transitionFixture()
        func make(_ clips: [SkeletalClip], keys: Int = 4) -> SkeletalClipPlayer? {
            SkeletalClipPlayer(skeleton: rig, clips: clips, maximumClips: 2, maximumKeyframes: keys)
        }
        XCTAssertNil(make([]))
        XCTAssertNil(make([a, b, a]))
        XCTAssertNil(make([a, b], keys: 3))
        let stale = try XCTUnwrap(Skeleton(id: rig.id, joints: rig.joints.dropLast() + [
            .init(id: 31, parentIndex: 0, restLocal: rig.joints[2].restLocal)
        ], maximumJoints: 3))
        XCTAssertNil(SkeletalClipPlayer(skeleton: stale, clips: [a], maximumClips: 1, maximumKeyframes: 2))
        var player = try XCTUnwrap(make([a, b]))
        let initial = player.pose
        XCTAssertTrue(player.advance(seconds: 0.25))
        let source = player.pose
        XCTAssertTrue(player.play(1, fadeSeconds: 0.5))
        XCTAssertTrue(player.advance(seconds: 0.25))
        let mid = try XCTUnwrap(rig.blendedPose(from: source, to: XCTUnwrap(b.sample(at: 0.25)), weight: 0.5))
        XCTAssertEqual(mid.locals, player.pose.locals)
        XCTAssertTrue(player.play(0, at: 0.5, wrap: .clamp, fadeSeconds: 0.125))
        XCTAssertTrue(player.advance(seconds: 0))
        XCTAssertEqual(mid.locals, player.pose.locals)
        XCTAssertFalse(player.play(-1, fadeSeconds: 0))
        XCTAssertFalse(player.play(1, at: .nan, fadeSeconds: 0))
        XCTAssertFalse(player.play(1, fadeSeconds: .infinity))
        XCTAssertFalse(player.advance(seconds: -.infinity))
        XCTAssertFalse(player.advance(seconds: -0.1))
        XCTAssertTrue(player.isTransitioning)
        XCTAssertEqual(player.timeSeconds, 0.5)
        XCTAssertTrue(player.advance(seconds: 2))
        XCTAssertFalse(player.isTransitioning)
        XCTAssertEqual(player.pose.locals, a.sample(at: 1)?.locals)
        XCTAssertTrue(player.play(0, fadeSeconds: 0))
        XCTAssertEqual(player.pose.locals, initial.locals)
        for _ in 0..<32 {
            XCTAssertTrue(player.advance(seconds: 1.25))
        }
        XCTAssertEqual(player.pose.locals, initial.locals)
        XCTAssertEqual(player.timeSeconds, 0)
    }

    func testFittingUsesLocalRotationsAndPreservesTheChain() throws {
        let (rig, _, _) = try transitionFixture()
        let pose = rig.restPose
        let bend: SIMD3<Float> = [0, 1, 0]
        let rotation = simd_quatf(angle: 0.3, axis: [0, 1, 0])
        XCTAssertNil(rig.fitting(pose, tip: 1, to: .zero, bendDirection: bend))
        XCTAssertNil(rig.fitting(pose, tip: 3, to: .zero, bendDirection: bend))
        XCTAssertNil(rig.fitting(pose, tip: 2, to: [.nan, 0, 0], bendDirection: bend))
        XCTAssertNil(rig.fitting(pose, tip: 2, to: [1, 0, 0], bendDirection: bend, tipOrientation: .zero))
        var scaled = pose.locals
        scaled[0] = try XCTUnwrap(.init(scale: [2, 1, 1]))
        XCTAssertNil(rig.fitting(try XCTUnwrap(rig.pose(localTransforms: scaled)), tip: 2,
                                 to: [1, 0, 0], bendDirection: bend))
        for target: SIMD3<Float> in [[1, 0, 1], [-3, 0, 0], [0, 0, 1]] {
            let fitted = try XCTUnwrap(rig.fitting(pose, tip: 2, to: target, bendDirection: bend,
                                                   tipOrientation: rotation.vector))
            XCTAssertEqual(fitted.locals.map(\.translation), pose.locals.map(\.translation))
            let m = try XCTUnwrap(rig.globalMatrices(for: fitted))
            let expected = simd_normalize(target) * min(simd_length(target), 2)
            XCTAssertLessThan(simd_distance(m[2].columns.3, SIMD4(expected, 1)), 0.00001)
            XCTAssertEqual(abs(simd_dot(simd_quatf(m[2]).vector, rotation.vector)), 1, accuracy: 0.00001)
        }
    }
}

extension SkeletalTransitionTests {
    func testSameClipInterruptionContinuesFromPublishedPoseAfterRejection() throws {
        let (rig, a, b) = try transitionFixture()
        var player = try XCTUnwrap(SkeletalClipPlayer(skeleton: rig, clips: [a, b],
                                                       maximumClips: 2, maximumKeyframes: 4))
        XCTAssertTrue(player.play(1, fadeSeconds: 0.5))
        XCTAssertTrue(player.advance(seconds: 0.25))
        let published = player.pose
        XCTAssertTrue(player.play(1, at: 0.5, wrap: .clamp, fadeSeconds: 0.5))
        let destination = try XCTUnwrap(b.sample(at: 0.75))
        let midpoint = try XCTUnwrap(rig.blendedPose(from: published, to: destination, weight: 0.5))
        for invalid: Double in [.nan, .infinity, -0.1] {
            XCTAssertFalse(player.advance(seconds: invalid))
            XCTAssertEqual(player.pose.locals, published.locals)
            XCTAssertEqual(player.index, 1)
            XCTAssertEqual(player.timeSeconds, 0.5)
        }
        XCTAssertTrue(player.advance(seconds: 0.25))
        XCTAssertEqual(player.pose.locals, midpoint.locals)
        XCTAssertTrue(player.advance(seconds: 0.25))
        XCTAssertEqual(player.pose.locals, b.sample(at: 1)?.locals)
        XCTAssertFalse(player.isTransitioning)
    }

    func testFitUnderMovingRotatedParentPreservesSegmentsAndWorldOrientation() throws {
        let yaw = simd_quatf(angle: 1.2, axis: [0,1,0])
        let roll = simd_quatf(angle: 0.5, axis: [0,0,1])
        let bend = simd_quatf(angle: -0.6, axis: [1,0,0])
        let parent = try XCTUnwrap(Skeleton.Transform(translation: [2,3,4], rotationXYZW: yaw.vector))
        let upper = try XCTUnwrap(Skeleton.Transform(translation: [0.2,1,0], rotationXYZW: roll.vector))
        let lower = try XCTUnwrap(Skeleton.Transform(translation: [0,-0.5,0], rotationXYZW: bend.vector))
        let end = try XCTUnwrap(Skeleton.Transform(translation: [0,-0.4,0]))
        let rig = try XCTUnwrap(Skeleton(id: 80, joints: [
            .init(id: 1, parentIndex: nil, restLocal: parent), .init(id: 2, parentIndex: 0, restLocal: upper),
            .init(id: 3, parentIndex: 1, restLocal: lower), .init(id: 4, parentIndex: 2, restLocal: end)
        ], maximumJoints: 4))
        let target = parent.translation + yaw.act(upper.translation) + SIMD3<Float>(0.15,-0.7,0.1)
        let fitted = try XCTUnwrap(rig.fitting(rig.restPose, tip: 3, to: target, bendDirection: [0,0,1],
                                               tipOrientation: roll.vector))
        let m = try XCTUnwrap(rig.globalMatrices(for: fitted))
        XCTAssertEqual(fitted.locals[0], parent)
        XCTAssertEqual(simd_distance(m[1].columns.3, m[2].columns.3), 0.5, accuracy: 0.00001)
        XCTAssertEqual(simd_distance(m[2].columns.3, m[3].columns.3), 0.4, accuracy: 0.00001)
        XCTAssertLessThan(simd_distance(m[3].columns.3, SIMD4(target, 1)), 0.00001)
        XCTAssertEqual(abs(simd_dot(simd_quatf(m[3]).vector, roll.vector)), 1, accuracy: 0.00001)
    }
}

extension SkeletalTransitionTests {
    func testStridePhaseUsesAcceptedDistanceWhileFadesUseWallTime() throws {
        let (rig, a, b) = try transitionFixture()
        var player = try XCTUnwrap(SkeletalClipPlayer(skeleton: rig, clips: [a,b], maximumClips: 2, maximumKeyframes: 4))
        XCTAssertTrue(player.advance(seconds: 0.1, distanceMetres: 0.25, metresPerCycle: 1))
        XCTAssertEqual(player.pose.locals, a.sample(at: 0.25)?.locals)
        let start = player.pose.locals
        for (time, travel, stride): (Double, Double, Double) in [
            (0,1,1), (1,1,0), (1,-1,1), (1,1,.nan), (.nan,1,1), (1,.infinity,1),
            (1,.greatestFiniteMagnitude,.leastNonzeroMagnitude)
        ] {
            XCTAssertFalse(player.advance(seconds: time, distanceMetres: travel, metresPerCycle: stride))
            XCTAssertEqual(player.pose.locals, start)
            XCTAssertEqual(player.timeSeconds, 0.25)
        }
        XCTAssertTrue(player.advance(seconds: 1, distanceMetres: 1, metresPerCycle: 1))
        XCTAssertEqual(player.pose.locals, start)
        XCTAssertTrue(player.play(1, at: 0.5, fadeSeconds: 0.25))
        XCTAssertTrue(player.advance(seconds: 0.25, distanceMetres: 0, metresPerCycle: 1))
        XCTAssertFalse(player.isTransitioning)
        XCTAssertEqual(player.pose.locals, b.sample(at: 0.5)?.locals)
    }
}

extension SkeletalTransitionTests {
    func testProportionalRigTransferUsesBindRelativeRotationsAndRejectsIncompatibleChains() throws {
        let (source, _, scaled) = try transitionFixture()
        let spin = simd_quatf(angle: 0.62, axis: [0,0,1])
        let bias = simd_quatf(angle: 0.35, axis: [0,1,0])
        let key = try XCTUnwrap(Skeleton.Transform(translation: [1,0,0], rotationXYZW: spin.vector))
        let clip = try XCTUnwrap(SkeletalClip(skeleton: source, durationSeconds: 1, tracks: [
            .init(jointIndex: 1, keyframes: [.init(timeSeconds: 0, transform: source.joints[1].restLocal),
                                            .init(timeSeconds: 1, transform: key)])
        ], maximumKeyframes: 2))
        func rig(id: UInt64 = 88, parent: Int = 1, jointID: UInt32 = 20,
                 axis: SIMD3<Float> = [1.3,0,0]) throws -> Skeleton {
            let offset = try XCTUnwrap(Skeleton.Transform(translation: axis, rotationXYZW: bias.vector))
            return try XCTUnwrap(Skeleton(id: id, joints: [
                source.joints[0], .init(id: jointID, parentIndex: 0, restLocal: offset),
                .init(id: 30, parentIndex: parent, restLocal: source.joints[2].restLocal)
            ], maximumJoints: 3))
        }
        let target = try rig()
        XCTAssertNil(clip.retargeted(to: target, maximumJoints: 2, maximumKeyframes: 2))
        XCTAssertNil(clip.retargeted(to: target, maximumJoints: 3, maximumKeyframes: 1))
        XCTAssertNil(scaled.retargeted(to: target, maximumJoints: 3, maximumKeyframes: 2))
        for bad in try [rig(id: source.id), rig(parent: 0), rig(jointID: 27), rig(axis: [0,1,0])] {
            XCTAssertNil(clip.retargeted(to: bad, maximumJoints: 3, maximumKeyframes: 2))
        }
        let result = try XCTUnwrap(clip.retargeted(to: target, maximumJoints: 3, maximumKeyframes: 2))
        for i in 0...60 {
            let time = Double(i) / 60
            let frame = try XCTUnwrap(result.sample(at: time))
            XCTAssertEqual(frame.skeletonID, target.id)
            XCTAssertEqual(frame.locals[1].translation.x, 1.3, accuracy: 0.0001)
            let expected = simd_quatf(angle: 0.62 * Float(time), axis: [0,0,1])
            let actual = bias.inverse * simd_quatf(vector: frame.locals[1].rotationXYZW)
            let relative = expected.inverse * actual
            XCTAssertLessThan(2 * atan2(simd_length(relative.imag), abs(relative.real)), 0.001)
        }
    }
}
