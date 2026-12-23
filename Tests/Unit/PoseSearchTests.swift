import AegisCore
import CryptoKit
import Foundation
import XCTest

final class PoseSearchTests: XCTestCase {
    private func checkpointBudget() throws -> PoseSearchCheckpointBudget {
        let playback = try XCTUnwrap(SkeletalPlaybackCheckpointBudget(maximumBytes: 4096, maximumJoints: 3,
            maximumClips: 2, maximumKeyframes: 8, maximumIdentityJointVisits: 9))
        return try XCTUnwrap(PoseSearchCheckpointBudget(maximumBytes: 4096, maximumCandidates: 3,
                                                       maximumFeatureVectors: 6, playback: playback))
    }
    private func rig(height: Float = 1) throws -> Skeleton {
        let root = try XCTUnwrap(Skeleton.Transform())
        let foot = try XCTUnwrap(Skeleton.Transform(translation: [0, -height, 0]))
        return try XCTUnwrap(Skeleton(id: 3, joints: [
            .init(id: 1, parentIndex: nil, restLocal: root),
            .init(id: 2, parentIndex: 0, restLocal: foot)
        ], maximumJoints: 2))
    }

    private func motion(_ skeleton: Skeleton, distance: Float, footX: Float) throws -> SkeletalClip {
        let end = try XCTUnwrap(Skeleton.Transform(translation: [0, 0, distance]))
        let foot = try XCTUnwrap(Skeleton.Transform(translation: [footX, -1, 0]))
        return try XCTUnwrap(SkeletalClip(skeleton: skeleton, durationSeconds: 1, tracks: [
            .init(jointIndex: 0, keyframes: [
                .init(timeSeconds: 0, transform: skeleton.joints[0].restLocal),
                .init(timeSeconds: 1, transform: end)]),
            .init(jointIndex: 1, keyframes: [.init(timeSeconds: 0, transform: foot)])
        ], maximumKeyframes: 3))
    }

    private let samples: [PoseSearch.Sample] = [
        .init(clip: 1, timeSeconds: 0.25, contact: .left),
        .init(clip: 0, timeSeconds: 0.5, contact: .right),
        .init(clip: 0, timeSeconds: 0, contact: .left)
    ]

    private func search(reversed: Bool = false) throws -> PoseSearch {
        let skeleton = try rig()
        return try PoseSearch(skeleton: skeleton, clips: [
            motion(skeleton, distance: -2, footX: 0), motion(skeleton, distance: 2, footX: 1)
        ], samples: reversed ? Array(samples.reversed()) : samples, featureJoints: [1], horizonSeconds: 0.5)
    }

    func testTrajectoryAndPoseUseActualSamplesAndContactsAreMandatory() throws {
        var motion = try search()
        XCTAssertEqual(try motion.select(displacementXZ: [0, 1], contact: .left,
                                         trajectoryWeight: 0, fadeSeconds: 0), samples[2])
        XCTAssertEqual(try motion.select(displacementXZ: [0, 1], contact: .left,
                                         trajectoryWeight: 0.75, fadeSeconds: 0), samples[0])
        XCTAssertEqual(motion.player.pose.locals[0].translation.z, 0.5)
        XCTAssertEqual(motion.player.pose.locals[1].translation.x, 1)
        XCTAssertEqual(try motion.select(displacementXZ: [0, -1], contact: .left,
                                         trajectoryWeight: 0, fadeSeconds: 0), samples[0])
        XCTAssertEqual(try motion.select(displacementXZ: [0, 1], contact: .right,
                                         trajectoryWeight: 1, fadeSeconds: 0), samples[1])
        XCTAssertEqual(motion.player.pose.locals[0].translation.z, -1)
    }

    func testInterruptAndRecoverFromInvalidQueriesWithoutPoseJump() throws {
        var motion = try search()
        try motion.select(displacementXZ: [0, 1], contact: .left, trajectoryWeight: 1, fadeSeconds: 0.5)
        XCTAssertTrue(motion.advance(seconds: 0.25))
        let midway = motion.player.pose.locals
        XCTAssertEqual(midway[1].translation.x, 0.5)
        XCTAssertThrowsError(try motion.select(displacementXZ: .zero, contact: .airborne,
                                               trajectoryWeight: 1, fadeSeconds: 0)) {
            XCTAssertEqual($0 as? PoseSearch.Failure, .noCompatibleContact)
        }
        XCTAssertThrowsError(try motion.select(displacementXZ: [.nan, 0], contact: .left,
                                               trajectoryWeight: 1, fadeSeconds: 0))
        XCTAssertThrowsError(try motion.select(displacementXZ: .zero, contact: .left,
                                               trajectoryWeight: -1, fadeSeconds: 0))
        XCTAssertFalse(motion.advance(seconds: -.infinity))
        XCTAssertTrue(motion.player.isTransitioning)
        XCTAssertEqual(motion.player.timeSeconds, 0.5)
        XCTAssertEqual(motion.player.pose.locals, midway)
        try motion.select(displacementXZ: [0, -1], contact: .left, trajectoryWeight: 1, fadeSeconds: 0.25)
        XCTAssertEqual(motion.player.pose.locals, midway)
        XCTAssertTrue(motion.advance(seconds: 0.25))
        XCTAssertEqual(motion.player.pose.locals[0].translation.z, -0.5)
        XCTAssertFalse(motion.player.isTransitioning)
    }

    func testAcceptedTravelKeepsPhaseAcrossBlockedAndSplitSteps() throws {
        var motion = try search()
        try motion.select(displacementXZ: [0, 1], contact: .left, trajectoryWeight: 1, fadeSeconds: 0.5)
        XCTAssertTrue(motion.advance(seconds: 0.5, distanceMetres: 0, metresPerCycle: 2))
        XCTAssertFalse(motion.player.isTransitioning)
        XCTAssertEqual(motion.player.timeSeconds, 0.25)
        let pose = motion.player.pose.locals
        XCTAssertFalse(motion.advance(seconds: 0, distanceMetres: 1, metresPerCycle: 2))
        XCTAssertFalse(motion.advance(seconds: 1, distanceMetres: 1, metresPerCycle: 0))
        XCTAssertEqual(motion.player.pose.locals, pose)
        var split = motion
        XCTAssertTrue(motion.advance(seconds: 0.5, distanceMetres: 1, metresPerCycle: 2))
        for _ in 0..<4 {
            XCTAssertTrue(split.advance(seconds: 0.125, distanceMetres: 0.25, metresPerCycle: 2))
        }
        XCTAssertEqual(motion.player.timeSeconds, 0.75)
        XCTAssertEqual(split.player.pose.locals, motion.player.pose.locals)
        XCTAssertTrue(motion.advance(seconds: 1, distanceMetres: 1, metresPerCycle: 2))
        XCTAssertEqual(motion.player.timeSeconds, 1)
    }

    func testTieOrderAndAdmissionFailures() throws {
        for reversed in [true, false] {
            var motion = try search(reversed: reversed)
            XCTAssertEqual(try motion.select(displacementXZ: .zero, contact: .left,
                                             trajectoryWeight: 1, fadeSeconds: 0), samples[2])
        }
        let skeleton = try rig()
        let clip = try motion(skeleton, distance: 1, footX: 0)
        let stale = try motion(rig(height: 2), distance: 1, footX: 0)
        XCTAssertThrowsError(try PoseSearch(skeleton: skeleton, clips: [stale], samples: [samples[2]],
                                            featureJoints: [1], horizonSeconds: 0.5))
        let invalid: [[PoseSearch.Sample]] = [
            [], [samples[0]], [samples[2], samples[2]], Array(repeating: samples[2], count: 513),
            [.init(clip: 0, timeSeconds: .nan, contact: .both)],
            [.init(clip: 0, timeSeconds: 0.75, contact: .both)]
        ]
        for entries in invalid {
            XCTAssertThrowsError(try PoseSearch(skeleton: skeleton, clips: [clip], samples: entries,
                                                featureJoints: [1], horizonSeconds: 0.5))
        }
        for joints in [[], [1, 1], [2], [0]] {
            XCTAssertThrowsError(try PoseSearch(skeleton: skeleton, clips: [clip], samples: [samples[2]],
                                                featureJoints: joints, horizonSeconds: 0.5))
        }
    }

    func testLargeRootTranslationPreservesSmallFootOffsetDuringSearch() throws {
        let skeleton = try rig()
        let root = try XCTUnwrap(Skeleton.Transform(translation: [16_777_216, 0, 0]))
        func take(_ x: Float) throws -> SkeletalClip {
            let foot = try XCTUnwrap(Skeleton.Transform(translation: [x, -1, 0]))
            return try XCTUnwrap(SkeletalClip(skeleton: skeleton, durationSeconds: 1, tracks: [
                .init(jointIndex: 0, keyframes: [.init(timeSeconds: 0, transform: root)]),
                .init(jointIndex: 1, keyframes: [.init(timeSeconds: 0, transform: foot)])
            ], maximumKeyframes: 2))
        }
        var motion = try PoseSearch(skeleton: skeleton, clips: [take(0), take(0.5)],
                                    samples: [samples[2], samples[0]], featureJoints: [1],
                                    horizonSeconds: 0.5, initialIndex: 1)
        XCTAssertEqual(try motion.select(displacementXZ: .zero, contact: .left,
                                         trajectoryWeight: 0, fadeSeconds: 0).clip, 1)
    }

    func testOverflowingGlobalHierarchyRejectedAtStartAndDuringAdvance() throws {
        let skeleton = try rig()
        let normal = try XCTUnwrap(Skeleton.Transform())
        let huge = try XCTUnwrap(Skeleton.Transform(scale: SIMD3(repeating: 1e20)))
        func clip(_ initial: Skeleton.Transform) throws -> SkeletalClip {
            let keys: [SkeletalClip.Keyframe] = [
                .init(timeSeconds: 0, transform: initial), .init(timeSeconds: 0.25, transform: normal),
                .init(timeSeconds: 0.5, transform: huge), .init(timeSeconds: 1, transform: normal)]
            return try XCTUnwrap(SkeletalClip(skeleton: skeleton, durationSeconds: 1, tracks: [
                .init(jointIndex: 0, keyframes: keys), .init(jointIndex: 1, keyframes: keys)
            ], maximumKeyframes: 8))
        }
        let good = try clip(normal)
        XCTAssertThrowsError(try PoseSearch(skeleton: skeleton, clips: [good, clip(huge)],
                                             samples: [samples[2]], featureJoints: [1],
                                             horizonSeconds: 0.25, initialIndex: 1)) {
            XCTAssertEqual($0 as? PoseSearch.Failure, .invalidPose)
        }
        var motion = try PoseSearch(skeleton: skeleton, clips: [good], samples: [samples[2]],
                                    featureJoints: [1], horizonSeconds: 0.25)
        let prior = motion.player.pose.locals
        XCTAssertFalse(motion.advance(seconds: 0.5))
        XCTAssertEqual(motion.player.pose.locals, prior)
        XCTAssertEqual(motion.player.timeSeconds, 0)
        XCTAssertTrue(motion.advance(seconds: 0.25))
        XCTAssertEqual(motion.player.timeSeconds, 0.25)
    }

    func testCheckpointPreservesInterruptedSelectionAndFutureChoices() throws {
        let budget = try checkpointBudget()
        var original = try search()
        _ = try original.select(displacementXZ: [0, 1], contact: .left, trajectoryWeight: 1, fadeSeconds: 0.5)
        XCTAssertTrue(original.advance(seconds: 0.125, distanceMetres: 0.05, metresPerCycle: 1))
        let record = try original.checkpoint(contentID: 77, tick: 19, budget: budget)
        var restored = try search(reversed: true)
        try restored.restoreCheckpoint((Data([4]) + record).dropFirst(), contentID: 77, tick: 19, budget: budget)
        XCTAssertEqual(restored.player.pose.locals, original.player.pose.locals)
        XCTAssertEqual(try restored.checkpoint(contentID: 77, tick: 19, budget: budget), record)
        for (elapsed, distance) in [(0.1, 0.0), (0.12, 0.08), (0.0, 0.0)] {
            XCTAssertTrue(original.advance(seconds: elapsed, distanceMetres: distance, metresPerCycle: 1))
            XCTAssertTrue(restored.advance(seconds: elapsed, distanceMetres: distance, metresPerCycle: 1))
            XCTAssertEqual(restored.player.pose.locals, original.player.pose.locals)
        }
        let next = try original.select(displacementXZ: [0, -1], contact: .right, trajectoryWeight: 1, fadeSeconds: 0.3)
        XCTAssertEqual(try restored.select(displacementXZ: [0, -1], contact: .right,
                                           trajectoryWeight: 1, fadeSeconds: 0.3), next)
        XCTAssertTrue(original.advance(seconds: 0.1))
        XCTAssertTrue(restored.advance(seconds: 0.1))
        XCTAssertEqual(restored.player.pose.locals, original.player.pose.locals)
    }

    func testCheckpointRejectsDifferentSearchAndMalformedRecordsAtomically() throws {
        let budget = try checkpointBudget()
        var original = try search()
        _ = try original.select(displacementXZ: [0, 1], contact: .left, trajectoryWeight: 1, fadeSeconds: 0.5)
        XCTAssertTrue(original.advance(seconds: 0.1))
        let record = try original.checkpoint(contentID: 77, tick: 19, budget: budget)
        let skeleton = try rig()
        let clips = try [motion(skeleton, distance: -2, footX: 0), motion(skeleton, distance: 2, footX: 1)]
        var changedContact = samples
        changedContact[0] = .init(clip: 1, timeSeconds: 0.25, contact: .both)
        var changedTime = samples
        changedTime[0] = .init(clip: 1, timeSeconds: 0.2, contact: .left)
        for (entries, horizon) in [(changedContact, 0.5), (changedTime, 0.5), (samples, 0.25)] {
            var candidate = try PoseSearch(skeleton: skeleton, clips: clips, samples: entries,
                                           featureJoints: [1], horizonSeconds: horizon)
            let before = candidate.player.pose.locals
            XCTAssertThrowsError(try candidate.restoreCheckpoint(record, contentID: 77, tick: 19, budget: budget))
            XCTAssertEqual(candidate.player.pose.locals, before)
        }
        var badChecksum = record
        badChecksum[badChecksum.index(before: badChecksum.endIndex)] ^= 1
        var body = Array(record.dropLast(32))
        body[40 + 64] = 1 // A valid nested loop is not a valid PoseSearch state.
        let innerEnd = body.count
        let nestedChecksum = SHA256.hash(data: Data(body[40..<(innerEnd - 32)]))
        body.replaceSubrange((innerEnd - 32)..<innerEnd, with: Array(nestedChecksum))
        let wrongWrap = Data(body + Array(SHA256.hash(data: Data(body))))
        for bad in [Data(record.dropLast()), record + Data([0]), badChecksum, wrongWrap] {
            var candidate = original, control = original
            XCTAssertThrowsError(try candidate.restoreCheckpoint(bad, contentID: 77, tick: 19, budget: budget))
            XCTAssertTrue(candidate.advance(seconds: 0.1))
            XCTAssertTrue(control.advance(seconds: 0.1))
            XCTAssertEqual(candidate.player.pose.locals, control.player.pose.locals)
        }
        var candidate = try search()
        XCTAssertThrowsError(try candidate.restoreCheckpoint(record, contentID: 77, tick: 20, budget: budget))
        try candidate.restoreCheckpoint(record, contentID: 77, tick: 19, budget: budget)
        XCTAssertEqual(candidate.player.pose.locals, original.player.pose.locals)
        let small = try XCTUnwrap(PoseSearchCheckpointBudget(maximumBytes: 4096, maximumCandidates: 2,
                                                             maximumFeatureVectors: 6, playback: budget.playback))
        XCTAssertThrowsError(try original.checkpoint(contentID: 77, tick: 19, budget: small))
        XCTAssertThrowsError(try candidate.restoreCheckpoint(record, contentID: 77, tick: 19, budget: small))
        let vectors = try XCTUnwrap(PoseSearchCheckpointBudget(maximumBytes: 4096, maximumCandidates: 3,
                                                               maximumFeatureVectors: 2, playback: budget.playback))
        XCTAssertThrowsError(try original.checkpoint(contentID: 77, tick: 19, budget: vectors))
        let short = try XCTUnwrap(PoseSearchCheckpointBudget(maximumBytes: 273, maximumCandidates: 3,
                                                             maximumFeatureVectors: 6, playback: budget.playback))
        let exact = try XCTUnwrap(PoseSearchCheckpointBudget(maximumBytes: 274, maximumCandidates: 3,
                                                             maximumFeatureVectors: 6, playback: budget.playback))
        XCTAssertThrowsError(try original.checkpoint(contentID: 77, tick: 19, budget: short))
        XCTAssertEqual(try original.checkpoint(contentID: 77, tick: 19, budget: exact).count, 274)
        XCTAssertThrowsError(try candidate.restoreCheckpoint(record, contentID: 77, tick: 19, budget: short))
    }

    func testCheckpointRejectsChangedFeatureOrderAndInvalidCenteredFadeSource() throws {
        let rest = try XCTUnwrap(Skeleton.Transform())
        let skeleton = try XCTUnwrap(Skeleton(id: 91, joints: [
            .init(id: 1, parentIndex: nil, restLocal: rest),
            .init(id: 2, parentIndex: 0, restLocal: rest),
            .init(id: 3, parentIndex: 1, restLocal: rest)
        ], maximumJoints: 3))
        let negative = try XCTUnwrap(Skeleton.Transform(translation: [-2e38, 0, 0]))
        let positive = try XCTUnwrap(Skeleton.Transform(translation: [2e38, 0, 0]))
        let normal = try XCTUnwrap(SkeletalClip(skeleton: skeleton, durationSeconds: 1, tracks: [
            .init(jointIndex: 0, keyframes: [.init(timeSeconds: 0, transform: rest)])
        ], maximumKeyframes: 1))
        let extreme = try XCTUnwrap(SkeletalClip(skeleton: skeleton, durationSeconds: 1, tracks: [
            .init(jointIndex: 0, keyframes: [.init(timeSeconds: 0, transform: negative)]),
            .init(jointIndex: 1, keyframes: [.init(timeSeconds: 0, transform: positive)]),
            .init(jointIndex: 2, keyframes: [.init(timeSeconds: 0, transform: positive)])
        ], maximumKeyframes: 3))
        let clips = [normal, extreme], entries = [PoseSearch.Sample(clip: 0, timeSeconds: 0, contact: .both)]
        let budget = try checkpointBudget()
        let search = try PoseSearch(skeleton: skeleton, clips: clips, samples: entries,
                                    featureJoints: [1, 2], horizonSeconds: 0.5)
        let record = try search.checkpoint(contentID: 77, tick: 19, budget: budget)
        var differentOrder = try PoseSearch(skeleton: skeleton, clips: clips, samples: entries,
                                            featureJoints: [2, 1], horizonSeconds: 0.5)
        XCTAssertThrowsError(try differentOrder.restoreCheckpoint(record, contentID: 77, tick: 19, budget: budget))

        var player = try XCTUnwrap(SkeletalClipPlayer(skeleton: skeleton, clips: clips,
                                                       maximumClips: 2, maximumKeyframes: 8))
        XCTAssertTrue(player.play(1, fadeSeconds: 0))
        XCTAssertNotNil(skeleton.globalMatrices(for: player.pose))
        var centered = player.pose.locals
        centered[0] = rest
        XCTAssertNil(skeleton.globalMatrices(for: try XCTUnwrap(skeleton.pose(localTransforms: centered))))
        XCTAssertTrue(player.play(0, wrap: .clamp, fadeSeconds: 1))
        XCTAssertTrue(player.advance(seconds: 0.5))
        centered = player.pose.locals
        centered[0] = rest
        XCTAssertNotNil(skeleton.globalMatrices(for: try XCTUnwrap(skeleton.pose(localTransforms: centered))))
        let nested = try player.checkpoint(contentID: 77, tick: 19, budget: budget.playback)
        var standalone = player
        try standalone.restoreCheckpoint(nested, contentID: 77, tick: 19, budget: budget.playback)
        XCTAssertEqual(standalone.pose.locals, player.pose.locals)
        let body = Array(record.prefix(40)) + Array(nested)
        let forged = Data(body + Array(SHA256.hash(data: Data(body))))
        var candidate = search
        XCTAssertThrowsError(try candidate.restoreCheckpoint(forged, contentID: 77, tick: 19, budget: budget))
        XCTAssertEqual(candidate.player.pose.locals, search.player.pose.locals)
        try candidate.restoreCheckpoint(record, contentID: 77, tick: 19, budget: budget)
    }
}
