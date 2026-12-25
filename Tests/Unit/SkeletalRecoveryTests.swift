import AegisCore
import simd
import XCTest

final class SkeletalRecoveryTests: XCTestCase {
    private func body(_ id: UInt64 = 77) throws -> SkeletalBody {
        let root = try XCTUnwrap(Skeleton.Transform(translation: [0,1,0]))
        let upper = try XCTUnwrap(Skeleton.Transform(translation: [0,-0.5,0]))
        let lower = try XCTUnwrap(Skeleton.Transform(translation: [0.25,-0.4,0]))
        let rig = try XCTUnwrap(Skeleton(id: id, joints: [
            .init(id: 1, parentIndex: nil, restLocal: root),
            .init(id: 2, parentIndex: 0, restLocal: upper),
            .init(id: 3, parentIndex: 1, restLocal: lower)
        ], maximumJoints: 3))
        return try XCTUnwrap(SkeletalBody(version: 1, skeletonID: id, skeleton: rig, source: .authored,
            kilograms: 1, segments: [.init(jointID: 1, kilograms: 1, localCenter: .zero)],
            landmarks: [.init(id: 10, jointID: 3, localPoint: .zero, localAxis: [0,1,0])]))
    }

    private func physical(_ body: SkeletalBody) throws -> Skeleton.Pose {
        var locals = body.skeleton.restPose.locals
        locals[0] = try XCTUnwrap(Skeleton.Transform(translation: [0,1.2,0]))
        return try XCTUnwrap(body.skeleton.pose(localTransforms: locals))
    }

    private func clip(_ body: SkeletalBody, rootHeight: Float = 1) throws -> SkeletalClip {
        let root = try XCTUnwrap(Skeleton.Transform(translation: [0,rootHeight,0]))
        return try XCTUnwrap(SkeletalClip(skeleton: body.skeleton, durationSeconds: 0.2, tracks: [
            .init(jointIndex: 0, keyframes: [.init(timeSeconds: 0, transform: root),
                                            .init(timeSeconds: 0.2, transform: root)])
        ], maximumKeyframes: 2))
    }

    private func limits(travel: Double = 0.5) throws -> SkeletalRecovery.Limits {
        try XCTUnwrap(.init(maximumRootTravelMetres: travel, maximumRootSpeed: 5, maximumJointAngularSpeed: 100,
                           positionToleranceMetres: 0.0001, angleToleranceRadians: 0.0001,
                           minimumHandoffContacts: 1, minimumProjectedSupportMarginMetres: 0))
    }

    private func contact(_ body: SkeletalBody) throws -> SkeletalBody.Contact {
        let sample = try XCTUnwrap(body.sample(body.skeleton.restPose))
        let target = try XCTUnwrap(sample.landmarks[10]?.point)
        return try XCTUnwrap(SkeletalBody.Contact(landmarkID: 10, target: target,
            orientationXYZW: simd_quatf(angle: 0.1, axis: [1,0,0]).vector, bendDirection: [1,0,0]))
    }

    // Independent projected support polygon in the same local coordinate
    // frame. It need not be an actual slope contact manifold in this fixture.
    private let support: [SIMD3<Float>] = [[-1,0,-1],[1,0.1,-1],[1,0.1,1],[-1,0,1]]

    func testPhysicalPoseStartsContinuousAndHandoffNeedsContactSupport() throws {
        let body = try body()
        let initial = try physical(body)
        var recovery = try SkeletalRecovery(body: body, clips: [clip(body)], physicalPose: initial,
            recoveryClip: 0, fadeSeconds: 0.2, limits: limits())
        XCTAssertEqual(recovery.pose.locals, initial.locals)
        let first = try recovery.advance(seconds: 0.1)
        XCTAssertFalse(first.readyForController)
        XCTAssertEqual(first.pose.locals[0].translation.y, 1.1, accuracy: 1e-5)
        XCTAssertThrowsError(try recovery.advance(seconds: 0.1)) {
            XCTAssertEqual($0 as? SkeletalRecovery.Failure, .handoffNotReady)
        }
        XCTAssertEqual(recovery.pose.locals, first.pose.locals)
        let foot = try contact(body)
        XCTAssertThrowsError(try recovery.advance(seconds: 0.1, contacts: [foot])) {
            XCTAssertEqual($0 as? SkeletalRecovery.Failure, .supportRefused)
        }
        XCTAssertEqual(recovery.pose.locals, first.pose.locals)
        let final = try recovery.advance(seconds: 0.1, contacts: [foot], supportPoints: support)
        XCTAssertTrue(final.readyForController)
        XCTAssertEqual(final.clipTime, 0.2)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(final.projectedSupportMarginMetres), 0)
        let point = try XCTUnwrap(body.sample(final.pose)?.landmarks[10]?.point)
        XCTAssertLessThan(simd_distance(point, foot.target), 0.0001)
        XCTAssertThrowsError(try recovery.advance(seconds: 0.1)) {
            XCTAssertEqual($0 as? SkeletalRecovery.Failure, .alreadyReady)
        }
    }

    func testRedirectUsesLastPublishedPoseAndRefusesMismatchedRig() throws {
        let body = try body()
        var recovery = try SkeletalRecovery(body: body, clips: [clip(body),clip(body, rootHeight: 1.1)],
            physicalPose: physical(body), recoveryClip: 0, fadeSeconds: 0.2, limits: limits())
        _ = try recovery.advance(seconds: 0.05)
        let frozen = recovery.pose.locals
        XCTAssertThrowsError(try recovery.redirect(to: 2, fadeSeconds: 0.2))
        XCTAssertEqual(recovery.pose.locals, frozen)
        try recovery.redirect(to: 1, fadeSeconds: 0.2)
        XCTAssertEqual(recovery.pose.locals, frozen)
        let after = try recovery.advance(seconds: 0.05)
        XCTAssertEqual(after.clipTime, 0.05)
        let expected = frozen[0].translation.y * (1 - 0.15625) + 1.1 * 0.15625
        XCTAssertEqual(after.pose.locals[0].translation.y, expected, accuracy: 1e-5)
        let other = try self.body(78)
        XCTAssertThrowsError(try SkeletalRecovery(body: body, clips: [clip(other)],
            physicalPose: physical(body), recoveryClip: 0, fadeSeconds: 0.2, limits: limits()))
    }

    func testRootAndBadContactsDoNotAdvanceClip() throws {
        let body = try body()
        let initial = try physical(body)
        var recovery = try SkeletalRecovery(body: body, clips: [clip(body)], physicalPose: initial,
            recoveryClip: 0, fadeSeconds: 0.2, limits: limits(travel: 0.005))
        XCTAssertThrowsError(try recovery.advance(seconds: 0.1)) {
            XCTAssertEqual($0 as? SkeletalRecovery.Failure, .rootMotionRefused)
        }
        XCTAssertEqual(recovery.pose.locals, initial.locals)
        let far = try XCTUnwrap(SkeletalBody.Contact(landmarkID: 10, target: [0,-9,0],
            orientationXYZW: [0,0,0,1], bendDirection: [1,0,0]))
        XCTAssertThrowsError(try recovery.advance(seconds: 0.001, contacts: [far])) {
            XCTAssertEqual($0 as? SkeletalRecovery.Failure, .contactRefused)
        }
        XCTAssertEqual(recovery.pose.locals, initial.locals)
        XCTAssertEqual(try recovery.advance(seconds: 0.001).clipTime, 0.001)
    }
}
