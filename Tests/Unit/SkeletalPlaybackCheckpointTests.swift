import AegisCore
import CryptoKit
import Foundation
import simd
import XCTest

final class SkeletalPlaybackCheckpointTests: XCTestCase {
    private func fixture() throws -> (Skeleton, [SkeletalClip], SkeletalPlaybackCheckpointBudget) {
        let identity = try XCTUnwrap(Skeleton.Transform())
        let offset = try XCTUnwrap(Skeleton.Transform(translation: [1, 0, 0]))
        let rig = try XCTUnwrap(Skeleton(id: 71, joints: [
            .init(id: 1, parentIndex: nil, restLocal: identity),
            .init(id: 2, parentIndex: 0, restLocal: offset),
            .init(id: 3, parentIndex: 1, restLocal: offset)
        ], maximumJoints: 3))
        let turn = simd_quatf(angle: 0.73, axis: simd_normalize(SIMD3<Float>(1, 2, 3)))
        let rotated = try XCTUnwrap(Skeleton.Transform(translation: [2, 0.3, 0], rotationXYZW: turn.vector))
        func clip(_ joint: Int, _ a: Skeleton.Transform, _ b: Skeleton.Transform) throws -> SkeletalClip {
            try XCTUnwrap(SkeletalClip(skeleton: rig, durationSeconds: 1, tracks: [
                .init(jointIndex: joint, keyframes: [.init(timeSeconds: 0, transform: a),
                                                     .init(timeSeconds: 1, transform: b)])
            ], maximumKeyframes: 2))
        }
        let budget = try XCTUnwrap(SkeletalPlaybackCheckpointBudget(maximumBytes: 4096, maximumJoints: 3,
            maximumClips: 2, maximumKeyframes: 4, maximumIdentityJointVisits: 9))
        return try (rig, [clip(1, offset, rotated), clip(0, identity, rotated)], budget)
    }

    private func player(_ rig: Skeleton, _ clips: [SkeletalClip]) throws -> SkeletalClipPlayer {
        try XCTUnwrap(SkeletalClipPlayer(skeleton: rig, clips: clips, maximumClips: 2, maximumKeyframes: 4))
    }

    func testExactRoundTripAcrossInterruptedFadesAndDistanceSchedules() throws {
        let (rig, clips, budget) = try fixture()
        var original = try player(rig, clips)
        func compare(_ value: SkeletalClipPlayer, tick: UInt64) throws {
            let data = try value.checkpoint(contentID: 19, tick: tick, budget: budget)
            var restored = try player(rig, clips)
            XCTAssertTrue(restored.play(1, fadeSeconds: 0))
            // Exercise a nonzero-index Data slice.
            let slice = (Data([9]) + data).dropFirst()
            try restored.restoreCheckpoint(slice, contentID: 19, tick: tick, budget: budget)
            XCTAssertEqual(restored.pose.locals, value.pose.locals)
            XCTAssertEqual(restored.index, value.index)
            XCTAssertEqual(restored.timeSeconds.bitPattern, value.timeSeconds.bitPattern)
            XCTAssertEqual(restored.isTransitioning, value.isTransitioning)
            XCTAssertEqual(try restored.checkpoint(contentID: 19, tick: tick, budget: budget), data)
            var expected = value
            for (time, distance) in [(0.125, 0.0), (0.17, 0.15), (0.0, 0.0), (0.7, 0.31)] {
                XCTAssertTrue(expected.advance(seconds: time, distanceMetres: distance, metresPerCycle: 1))
                XCTAssertTrue(restored.advance(seconds: time, distanceMetres: distance, metresPerCycle: 1))
                XCTAssertEqual(restored.pose.locals, expected.pose.locals)
                XCTAssertEqual(restored.timeSeconds.bitPattern, expected.timeSeconds.bitPattern)
            }
            XCTAssertTrue(expected.play(0, at: 0.5, wrap: .clamp, fadeSeconds: 0.3))
            XCTAssertTrue(restored.play(0, at: 0.5, wrap: .clamp, fadeSeconds: 0.3))
            XCTAssertTrue(expected.advance(seconds: 0.1))
            XCTAssertTrue(restored.advance(seconds: 0.1))
            XCTAssertEqual(restored.pose.locals, expected.pose.locals)
        }
        try compare(original, tick: 0)
        XCTAssertTrue(original.advance(seconds: 0.27))
        XCTAssertTrue(original.play(1, at: 0.1, fadeSeconds: 0.8))
        try compare(original, tick: 1) // fade just started
        XCTAssertTrue(original.advance(seconds: 0.19))
        try compare(original, tick: 2) // partially blended
        XCTAssertTrue(original.play(0, at: 0.37, wrap: .clamp, fadeSeconds: 0.6))
        XCTAssertTrue(original.advance(seconds: 0.11))
        try compare(original, tick: 3) // interrupted blend
        XCTAssertTrue(original.advance(seconds: 2))
        try compare(original, tick: 4) // completed, clamped
        XCTAssertTrue(original.play(1, at: 1, wrap: .loop, fadeSeconds: 0))
        try compare(original, tick: 5) // loop seam
    }

    func testMalformedAndIncompatibleRecordsLeavePlayerUnchanged() throws {
        let (rig, clips, budget) = try fixture()
        var value = try player(rig, clips)
        XCTAssertTrue(value.advance(seconds: 0.23))
        XCTAssertTrue(value.play(1, fadeSeconds: 0.7))
        XCTAssertTrue(value.advance(seconds: 0.18))
        let valid = try value.checkpoint(contentID: 19, tick: 7, budget: budget)
        func changed(_ edit: (inout [UInt8]) -> Void) -> Data {
            var body = Array(valid.dropLast(32))
            edit(&body)
            return Data(body + Array(SHA256.hash(data: Data(body))))
        }
        func put(_ value: UInt64, at index: Int, in bytes: inout [UInt8]) {
            for i in 0..<8 { bytes[index + i] = UInt8(truncatingIfNeeded: value >> ((7 - i) * 8)) }
        }
        var bad: [Data] = [Data(valid.dropLast()), valid + Data([0])]
        var corruptChecksum = valid
        corruptChecksum[corruptChecksum.index(before: corruptChecksum.endIndex)] ^= 1
        bad.append(corruptChecksum)
        bad.append(changed { $0[64] = 2 })
        bad.append(changed { $0[65] = 2 })
        bad.append(changed { $0[60...63] = [255, 255, 255, 255] })
        bad.append(changed { put(Double.nan.bitPattern, at: 66, in: &$0) })
        bad.append(changed { put(0, at: 74, in: &$0) })
        bad.append(changed { put(Double(1).bitPattern, at: 82, in: &$0) })
        bad.append(changed { $0[90...93] = [0x7f, 0xc0, 0, 0] })
        bad.append(changed { for i in 102..<118 { $0[i] = 0 } })
        bad.append(changed { for i in 118..<122 { $0[i] = 0 } })
        for invalid in bad {
            var candidate = value, control = value
            XCTAssertThrowsError(try candidate.restoreCheckpoint(invalid, contentID: 19, tick: 7, budget: budget))
            XCTAssertEqual(try candidate.checkpoint(contentID: 19, tick: 7, budget: budget), valid)
            XCTAssertTrue(candidate.advance(seconds: 0.1))
            XCTAssertTrue(control.advance(seconds: 0.1))
            XCTAssertEqual(candidate.pose.locals, control.pose.locals)
        }
        for (content, tick): (UInt64, UInt64) in [(0, 7), (20, 7), (19, 8)] {
            var candidate = value
            XCTAssertThrowsError(try candidate.restoreCheckpoint(valid, contentID: content, tick: tick, budget: budget))
            XCTAssertEqual(candidate.pose.locals, value.pose.locals)
        }
        var reversed = try player(rig, Array(clips.reversed()))
        XCTAssertThrowsError(try reversed.restoreCheckpoint(valid, contentID: 19, tick: 7, budget: budget))
        try reversed.restoreCheckpoint(try reversed.checkpoint(contentID: 19, tick: 7, budget: budget),
                                       contentID: 19, tick: 7, budget: budget)
    }

    func testExplicitBudgetsRejectBeforeCaptureAndRestore() throws {
        let (rig, clips, budget) = try fixture()
        let value = try player(rig, clips)
        let valid = try value.checkpoint(contentID: 19, tick: 0, budget: budget)
        XCTAssertNil(SkeletalPlaybackCheckpointBudget(maximumBytes: 121, maximumJoints: 3, maximumClips: 2,
                                                       maximumKeyframes: 4, maximumIdentityJointVisits: 9))
        for small in [
            SkeletalPlaybackCheckpointBudget(maximumBytes: 4096, maximumJoints: 2, maximumClips: 2,
                                              maximumKeyframes: 4, maximumIdentityJointVisits: 9),
            SkeletalPlaybackCheckpointBudget(maximumBytes: 4096, maximumJoints: 3, maximumClips: 1,
                                              maximumKeyframes: 4, maximumIdentityJointVisits: 9),
            SkeletalPlaybackCheckpointBudget(maximumBytes: 4096, maximumJoints: 3, maximumClips: 2,
                                              maximumKeyframes: 3, maximumIdentityJointVisits: 9),
            SkeletalPlaybackCheckpointBudget(maximumBytes: 4096, maximumJoints: 3, maximumClips: 2,
                                              maximumKeyframes: 4, maximumIdentityJointVisits: 8)
        ] {
            let limit = try XCTUnwrap(small)
            XCTAssertThrowsError(try value.checkpoint(contentID: 19, tick: 0, budget: limit))
            var candidate = value
            XCTAssertThrowsError(try candidate.restoreCheckpoint(valid, contentID: 19, tick: 0, budget: limit))
            XCTAssertEqual(candidate.pose.locals, value.pose.locals)
        }
        var fading = value
        XCTAssertTrue(fading.play(1, fadeSeconds: 1))
        let short = try XCTUnwrap(SkeletalPlaybackCheckpointBudget(maximumBytes: 241, maximumJoints: 3,
            maximumClips: 2, maximumKeyframes: 4, maximumIdentityJointVisits: 9))
        let exact = try XCTUnwrap(SkeletalPlaybackCheckpointBudget(maximumBytes: 242, maximumJoints: 3,
            maximumClips: 2, maximumKeyframes: 4, maximumIdentityJointVisits: 9))
        XCTAssertThrowsError(try fading.checkpoint(contentID: 19, tick: 0, budget: short))
        XCTAssertEqual(try fading.checkpoint(contentID: 19, tick: 0, budget: exact).count, 242)
        var inactive = Array(valid.dropLast(32))
        inactive[74] = 0x80 // Negative zero is not the canonical inactive fade.
        let invalid = Data(inactive + Array(SHA256.hash(data: Data(inactive))))
        var candidate = value
        XCTAssertThrowsError(try candidate.restoreCheckpoint(invalid, contentID: 19, tick: 0, budget: budget))
        XCTAssertEqual(candidate.pose.locals, value.pose.locals)
    }

    func testIdentityIncludesExactClipContentAndEachClipRig() throws {
        let (rig, clips, budget) = try fixture()
        let original = try player(rig, clips)
        let saved = try original.checkpoint(contentID: 19, tick: 1, budget: budget)
        let changed = try XCTUnwrap(Skeleton.Transform(translation: [2.1, 0.3, 0]))
        let replacement = try XCTUnwrap(SkeletalClip(skeleton: rig, durationSeconds: 1, tracks: [
            .init(jointIndex: 1, keyframes: [.init(timeSeconds: 0, transform: rig.joints[1].restLocal),
                                             .init(timeSeconds: 1, transform: changed)])
        ], maximumKeyframes: 2))
        var differentKey = try player(rig, [replacement, clips[1]])
        XCTAssertThrowsError(try differentKey.restoreCheckpoint(saved, contentID: 19, tick: 1, budget: budget))

        let last = rig.joints[2]
        let negativeZero = try XCTUnwrap(Skeleton.Transform(translation: [1, 0, -Float.zero]))
        let alternate = try XCTUnwrap(Skeleton(id: rig.id, joints: [rig.joints[0], rig.joints[1],
            .init(id: last.id, parentIndex: last.parentIndex, restLocal: negativeZero)], maximumJoints: 3))
        XCTAssertEqual(alternate.joints, rig.joints) // Numeric equality hides the zero sign.
        let base = try XCTUnwrap(SkeletalClip(skeleton: rig, durationSeconds: 1, tracks: [
            .init(jointIndex: 1, keyframes: [.init(timeSeconds: 0, transform: rig.joints[1].restLocal)])
        ], maximumKeyframes: 1))
        let signed = try XCTUnwrap(SkeletalClip(skeleton: alternate, durationSeconds: 1, tracks: [
            .init(jointIndex: 1, keyframes: [.init(timeSeconds: 0, transform: rig.joints[1].restLocal)])
        ], maximumKeyframes: 1))
        let a = try player(rig, [base])
        var b = try player(rig, [signed])
        let exact = try a.checkpoint(contentID: 19, tick: 2, budget: budget)
        XCTAssertThrowsError(try b.restoreCheckpoint(exact, contentID: 19, tick: 2, budget: budget))
    }
}
