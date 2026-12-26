import AegisCore
import simd
import XCTest

final class DigitCurlTests: XCTestCase {
    private typealias V = SIMD3<Float>
    private typealias Curl = SkeletalBody.DigitCurl
    private typealias Limit = SkeletalBody.JointLimit
    private let x = V(1,0,0), y = V(0,1,0), z = V(0,0,1)

    private func body(length: Float = 0.04, turned: Bool = false,
                      limits: [Limit] = [], rigID: UInt64 = 7) throws -> SkeletalBody {
        let orientation = simd_quatf(angle: 0.8, axis: y)
        let wrist = try XCTUnwrap(Skeleton.Transform(translation: [1,2,3], rotationXYZW: orientation.vector))
        let swivel = simd_quatf(angle: turned ? .pi / 2 : 0, axis: y)
        let base = try XCTUnwrap(Skeleton.Transform(translation: [0,-length,0], rotationXYZW: swivel.vector))
        let link = try XCTUnwrap(Skeleton.Transform(translation: [0,-length,0]))
        let rig = try XCTUnwrap(Skeleton(id: rigID, joints: [
            .init(id: 42, parentIndex: nil, restLocal: wrist),
            .init(id: 28, parentIndex: 0, restLocal: base),
            .init(id: 90, parentIndex: 0, restLocal: link),
            .init(id: 34, parentIndex: 1, restLocal: link),
            .init(id: 55, parentIndex: 3, restLocal: link),
            .init(id: 11, parentIndex: 2, restLocal: link),
            .init(id: 12, parentIndex: 2, restLocal: link)
        ], maximumJoints: 7))
        return try XCTUnwrap(SkeletalBody(version: 1, skeletonID: rig.id, skeleton: rig, source: .authored,
            kilograms: 1, segments: [.init(jointID: 42, kilograms: 1, localCenter: .zero)],
            landmarks: [.init(id: 8, jointID: 42, localPoint: .zero, localAxis: y)], jointLimits: limits))
    }

    private func shape(_ id: UInt32, _ bends: [Float], fan: Float = 0, weight: Float = 1) throws -> Curl {
        try XCTUnwrap(Curl(tipJointID: id, bendAxis: z, bendsRadians: bends,
                           spreadAxis: x, spreadRadians: fan, weight: weight))
    }

    func testKnuckleFanAndThreeCurlsInThePalmFrameAcrossTwoHandSizes() throws {
        // The second hand has a 90° bind twist around the finger. Its
        // local bend axis is different, but the desired path is the same.
        for (length, turned) in [(Float(0.035), false), (Float(0.052), true)] {
            let hand = try body(length: length, turned: turned)
            let start = hand.skeleton.restPose
            let bends: [Float] = [-0.25,-0.5,-0.2]
            let curl = try shape(55, bends, fan: 0.17)
            let other = try shape(11, [0.2,0.3], weight: 0.35)
            let pose = try XCTUnwrap(hand.curlingDigits(start, palmJointID: 42, curls: [curl,other]))
            XCTAssertEqual(pose.locals[0], start.locals[0])
            XCTAssertEqual(pose.locals[6], start.locals[6])
            XCTAssertEqual(pose.locals.map(\.translation), start.locals.map(\.translation))
            let palm = try XCTUnwrap(hand.skeleton.globalMatrices(for: pose))
            let inverse = palm[0].inverse
            var point = V(0,-length,0)
            var angle: Float = 0
            for (slot, i) in [1,3,4].enumerated() {
                angle += bends[slot]
                let dy = -length * cos(angle)
                point += [length * sin(angle), dy * cos(0.17), dy * sin(0.17)]
                let pad = inverse * palm[i] * SIMD4<Float>(0,-length,0,1)
                XCTAssertLessThan(simd_distance(pad, SIMD4(point,1)), 0.000002)
            }
            let angle2 = simd_quatf(vector: pose.locals[5].rotationXYZW).angle
            XCTAssertEqual(angle2, 0.105, accuracy: 0.00001)
            XCTAssertEqual(hand.curlingDigits(start, palmJointID: 42, curls: [other,curl])?.locals, pose.locals)
            // Reapplying a full shape to that hand does not accumulate bend.
            XCTAssertEqual(hand.curlingDigits(pose, palmJointID: 42, curls: [curl])?.locals, pose.locals)
            let absent = try shape(55, [0.9,1.1,0.6], weight: 0)
            XCTAssertEqual(hand.curlingDigits(pose, palmJointID: 42, curls: [absent])?.locals, pose.locals)
        }
    }

    func testRotationKeysAndFadesKeepRigidOffsetsForCurlAndContact() throws {
        let hand = try body(length: 0.031), rig = hand.skeleton
        let rest = rig.joints[5].restLocal
        let rotated = try XCTUnwrap(Skeleton.Transform(translation: rest.translation,
            rotationXYZW: simd_quatf(angle: 0.45, axis: z).vector))
        let clip = try XCTUnwrap(SkeletalClip(skeleton: rig, durationSeconds: 1, tracks: [
            .init(jointIndex: 5, keyframes: [.init(timeSeconds: 0, transform: rest),
                                             .init(timeSeconds: 1, transform: rotated)])
        ], maximumKeyframes: 2))
        let curl = try shape(11, [0.2,0.3], weight: 0.6)
        let pad = try XCTUnwrap(Skeleton.DigitContact(distal: 5, pad: [0,-0.021,0], goal: [0.016,-0.070,0],
            bendDirection: -x, maximumAngles: [.pi,.pi]))
        func check(_ pose: Skeleton.Pose) throws {
            XCTAssertEqual(pose.locals[5].translation, rest.translation)
            let free = try XCTUnwrap(hand.curlingDigits(pose, palmJointID: 42, curls: [curl]))
            XCTAssertNotNil(rig.fittingDigits(free, palm: 0, contacts: [pad], toleranceMetres: 0.00001))
        }
        // At one third, weighting the two identical 31 mm offsets can lose one ULP.
        let last = try XCTUnwrap(clip.sample(at: 1))
        try check(XCTUnwrap(clip.sample(at: 1.0 / 3)))
        try check(XCTUnwrap(rig.blendedPose(from: rig.restPose, to: last, weight: 1.0 / 3)))

        let budget = try XCTUnwrap(SkeletalPlaybackCheckpointBudget(maximumBytes: 1024, maximumJoints: 7,
            maximumClips: 1, maximumKeyframes: 2, maximumIdentityJointVisits: 14))
        var player = try XCTUnwrap(SkeletalClipPlayer(skeleton: rig, clips: [clip], maximumClips: 1,
                                                      maximumKeyframes: 2))
        var restored = player
        XCTAssertTrue(player.play(0, fadeSeconds: 1))
        XCTAssertTrue(player.advance(seconds: 1.0 / 3))
        XCTAssertTrue(player.play(0, at: 0.5, fadeSeconds: 1))
        XCTAssertTrue(player.advance(seconds: 1.0 / 3))
        let data = try player.checkpoint(contentID: 17, tick: 40, budget: budget)
        try restored.restoreCheckpoint(data, contentID: 17, tick: 40, budget: budget)
        for _ in 0...60 {
            XCTAssertEqual(restored.pose.locals, player.pose.locals)
            try check(restored.pose)
            XCTAssertTrue(restored.advance(seconds: 1.0 / 60))
            XCTAssertTrue(player.advance(seconds: 1.0 / 60))
        }
        // An actual change to a bone length still invalidates both fits.
        var moved = last.locals
        moved[5] = try XCTUnwrap(.init(translation: [0,rest.translation.y.nextUp,0]))
        let invalid = try XCTUnwrap(rig.pose(localTransforms: moved))
        XCTAssertNil(hand.curlingDigits(invalid, palmJointID: 42, curls: [curl]))
        XCTAssertNil(rig.fittingDigits(invalid, palm: 0, contacts: [pad], toleranceMetres: 0.00001))
        try check(last)
    }

    func testRejectsMismatchedAndOverlappingChainsAndRecovers() throws {
        let hand = try body(), pose = hand.skeleton.restPose
        let curl = try shape(11, [0.25,0.5])
        func fit(_ requests: [Curl], _ palm: UInt32 = 42) -> Skeleton.Pose? {
            hand.curlingDigits(pose, palmJointID: palm, curls: requests)
        }
        XCTAssertNil(fit([]))
        XCTAssertNil(fit(Array(repeating: curl, count: 6)))
        XCTAssertNil(fit([curl], 0))
        XCTAssertNil(fit([curl], 28))
        XCTAssertNil(fit([curl, curl]))
        XCTAssertNil(fit([curl, try shape(12, [0,0])]))
        XCTAssertNil(fit([curl, try shape(55, [0,0])]))
        XCTAssertNil(fit([try shape(11, [0,0,0])]))
        XCTAssertNil(fit([try shape(202, [0,0])]))
        let mismatch = try body(rigID: 100).skeleton.restPose
        XCTAssertNil(hand.curlingDigits(mismatch, palmJointID: 42, curls: [curl]))
        var locals = pose.locals
        locals[5] = try XCTUnwrap(.init(translation: [0,-0.043,0]))
        let stretched = try XCTUnwrap(hand.skeleton.pose(localTransforms: locals))
        XCTAssertNil(hand.curlingDigits(stretched, palmJointID: 42, curls: [curl]))
        locals[5] = try XCTUnwrap(.init(translation: [0,-0.04,0], scale: [1,2,1]))
        let scaled = try XCTUnwrap(hand.skeleton.pose(localTransforms: locals))
        XCTAssertNil(hand.curlingDigits(scaled, palmJointID: 42, curls: [curl]))
        XCTAssertEqual(fit([curl])?.locals[0], pose.locals[0])
        XCTAssertEqual(pose.locals, hand.skeleton.restPose.locals)
    }

    func testValidatesParametersBothEndpointsAndTheBlendedPose() throws {
        for bad: [Float] in [[],[0],[0,0,0,0],[.nan,0],[0,1.58],[0,-1.58],[0,.infinity]] {
            XCTAssertNil(Curl(tipJointID: 11, bendAxis: z, bendsRadians: bad, spreadAxis: x, spreadRadians: 0))
        }
        for bad in [V.zero, x, z * 1.01, [0,.nan,1], [0,.infinity,0]] {
            XCTAssertNil(Curl(tipJointID: 11, bendAxis: bad, bendsRadians: [0,0], spreadAxis: x, spreadRadians: 0))
            XCTAssertNil(Curl(tipJointID: 11, bendAxis: x, bendsRadians: [0,0], spreadAxis: bad, spreadRadians: 0))
        }
        for bad: Float in [-1.01,1.01,.nan,.infinity] {
            XCTAssertNil(Curl(tipJointID: 11, bendAxis: z, bendsRadians: [0,0], spreadAxis: x, spreadRadians: bad))
            XCTAssertNil(Curl(tipJointID: 11, bendAxis: z, bendsRadians: [0,0], spreadAxis: x,
                              spreadRadians: 0, weight: bad))
        }
        let pair = try XCTUnwrap(Limit.Coupling(parentRatio: 0.5, toleranceRadians: 0.001))
        let a = try XCTUnwrap(Limit(jointID: 90, localAxis: z, twistRadians: [-2.9,1.3], maximumSwingRadians: 0))
        let b = try XCTUnwrap(Limit(jointID: 11, localAxis: z, twistRadians: [-1.5,0.9],
                                    maximumSwingRadians: 0, coupling: pair))
        let hand = try body(limits: [a,b]), source = hand.skeleton.restPose
        for weight: Float in [0,0.5,1] {
            XCTAssertNil(try hand.curlingDigits(source, palmJointID: 42, curls: [shape(11,[0.3,0.4],weight: weight)]))
        }
        var locals = source.locals
        for (i, angle) in [(2,Float(-2.7)),(5,Float(-1.35))] {
            locals[i] = try XCTUnwrap(.init(translation: locals[i].translation,
                                           rotationXYZW: simd_quatf(angle: angle, axis: z).vector))
        }
        let start = try XCTUnwrap(hand.skeleton.pose(localTransforms: locals))
        let good = try shape(11, [1,0.5])
        XCTAssertNotNil(hand.curlingDigits(start, palmJointID: 42, curls: [good]))
        // The shortest knuckle arc crosses the forbidden back of the joint.
        let middle = try shape(11, [1,0.5], weight: 0.5)
        XCTAssertNil(hand.curlingDigits(start, palmJointID: 42, curls: [middle]))
        XCTAssertNotNil(hand.curlingDigits(source, palmJointID: 42, curls: [middle]))
    }
}
