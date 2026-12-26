import AegisCore
import simd
import XCTest

final class SkeletalClearanceTests: XCTestCase {
    typealias Sphere = SkeletalClearance.Sphere
    typealias V = SIMD3<Float>
    let axis = V(0, 0, 1)
    let unit = V(1, 0, 0)

    private func ball(_ id: UInt32, _ point: V, _ radius: Float = 0.0625) throws -> Sphere {
        try XCTUnwrap(Sphere(jointID: id, localCenter: point, radiusMetres: radius))
    }

    private func body(_ root: Skeleton.Transform = .init()!,
                      limits: [SkeletalBody.JointLimit] = []) throws -> SkeletalBody {
        // The other branch is interleaved with the descendants of 20.
        let rig = try XCTUnwrap(Skeleton(id: 7, joints: [
            .init(id: 40, parentIndex: nil, restLocal: root),
            .init(id: 20, parentIndex: 0, restLocal: .init()!),
            .init(id: 10, parentIndex: 0, restLocal: .init()!),
            .init(id: 30, parentIndex: 1, restLocal: .init()!),
            .init(id: 50, parentIndex: nil, restLocal: .init()!)
        ], maximumJoints: 5))
        return try XCTUnwrap(SkeletalBody(version: 1, skeletonID: rig.id, skeleton: rig, source: .authored,
            kilograms: 1, segments: [.init(jointID: 40, kilograms: 1, localCenter: .zero)],
            landmarks: [.init(id: 9, jointID: 30, localPoint: unit, localAxis: axis)], jointLimits: limits))
    }

    private func fit(_ body: SkeletalBody, _ moving: [Sphere], _ obstacles: [Sphere]) throws -> SkeletalClearance {
        try XCTUnwrap(SkeletalClearance(body: body, pivotJointID: 20, moving: moving, obstacles: obstacles))
    }

    func testInteriorProbeWithClearEndsAndRotatedParent() throws {
        let tilt = simd_quatf(angle: .pi / 3, axis: unit)
        let profile = try body(XCTUnwrap(.init(translation: [1, 2, 3], rotationXYZW: tilt.vector)))
        let original = profile.skeleton.restPose
        let endpoints = try [ball(20, .zero), ball(30, unit)]
        let obstacle = try [ball(10, unit * 0.5)]
        let ends = try fit(profile, endpoints, obstacle)
        let around = tilt.act(axis)
        XCTAssertEqual(ends.fit(original, axis: around, maximumRadians: 0,
                                clearanceMetres: 0.01)?.pose.locals, original.locals)
        let solver = try fit(profile, endpoints + [ball(30, unit * 0.5)], obstacle)
        XCTAssertNil(solver.fit(original, axis: around, maximumRadians: 0, clearanceMetres: 0.01))
        XCTAssertNil(solver.fit(original, axis: around, maximumRadians: 0.26, clearanceMetres: 0.01))
        let solved = try XCTUnwrap(solver.fit(original, axis: around, maximumRadians: 0.4, clearanceMetres: 0.01))
        XCTAssertEqual(solved.radians, 2 * asin(Float(0.135)), accuracy: 0.000002)
        XCTAssertGreaterThanOrEqual(solved.minimumGapMetres, 0.01)
        XCTAssertLessThan(solved.minimumGapMetres, 0.010001)
        for i in original.locals.indices where i != 1 {
            XCTAssertEqual(solved.pose.locals[i], original.locals[i])
        }
        XCTAssertEqual(solved.pose.locals[1].translation, original.locals[1].translation)
        let p = try XCTUnwrap(profile.sample(solved.pose)?.landmarks[9]?.point)
        let expected = V(1, 2, 3) + tilt.act(V(cos(solved.radians), sin(solved.radians), 0))
        XCTAssertLessThan(simd_distance(p, expected), 0.000001)
        let locked = try XCTUnwrap(solver.fit(solved.pose, axis: around, maximumRadians: 0, clearanceMetres: 0.01))
        XCTAssertEqual(locked.radians, 0)
        XCTAssertEqual(locked.pose.locals, solved.pose.locals)
    }

    func testWrappedForbiddenIntervalAndFirstGapIndependentOfOrder() throws {
        let profile = try body()
        let moving = try [ball(20, unit, 0.5)]
        let wrapped = try ball(10, [cos(-3), sin(-3), 0], 1.3)
        for first in [true, false] {
            for radius: Float in [0.65, 0.25] {
                let front = try ball(40, unit, radius)
                let solver = try fit(profile, moving, first ? [front, wrapped] : [wrapped, front])
                let result = solver.fit(profile.skeleton.restPose, axis: axis,
                                        maximumRadians: .pi / 2, clearanceMetres: 0)
                if radius > 0.5 {
                    // The second obstacle begins before the first one clears.
                    XCTAssertNil(result)
                } else {
                    XCTAssertEqual(try XCTUnwrap(result).radians, 2 * asin(Float(0.375)), accuracy: 0.000002)
                }
            }
        }
    }

    func testCommonTranslationDoesNotEraseOverlapsOrOffsets() throws {
        for origin: Float in [0, 8192, -8192] {
            let profile = try body(XCTUnwrap(.init(translation: [origin, 0, 0])))
            let input = profile.skeleton.restPose
            let a = V(0.00051, 0, 0), b = V(0.00045, 0, 0)
            let solver = try fit(profile, [ball(20, a, 0.0001)], [ball(10, b, 0.0001)])
            XCTAssertNil(solver.fit(input, axis: axis, maximumRadians: 0, clearanceMetres: 0))
            var locals = input.locals
            locals[1] = try XCTUnwrap(.init(translation: a))
            locals[2] = try XCTUnwrap(.init(translation: b))
            let translated = try XCTUnwrap(profile.skeleton.pose(localTransforms: locals))
            let joints = try fit(profile, [ball(20, .zero, 0.0001)], [ball(10, .zero, 0.0001)])
            XCTAssertNil(joints.fit(translated, axis: axis, maximumRadians: 0, clearanceMetres: 0))
            // The obstacle follows the pose instead of being fixed at its rest position.
            locals[2] = try XCTUnwrap(.init(translation: [0.0002, 0, 0]))
            let clear = try XCTUnwrap(profile.skeleton.pose(localTransforms: locals))
            let result = try XCTUnwrap(joints.fit(clear, axis: axis, maximumRadians: 0, clearanceMetres: 0))
            XCTAssertEqual(result.minimumGapMetres, 0.00011, accuracy: 1e-9)
        }
    }

    func testStationaryTangencyAndMicrometreGap() throws {
        let profile = try body()
        let input = profile.skeleton.restPose
        let moving = try [ball(20, .zero), ball(30, unit)]
        let stationary = try fit(profile, moving, [ball(40, [0, 0, 0.125]), ball(10, unit)])
        let result = try XCTUnwrap(stationary.fit(input, axis: axis, maximumRadians: 0.5, clearanceMetres: 0))
        XCTAssertGreaterThan(result.radians, 0)
        XCTAssertEqual(result.minimumGapMetres, 0)
        XCTAssertNil(stationary.fit(input, axis: axis, maximumRadians: 0.5, clearanceMetres: 0.000001))
        let narrow = try fit(profile, [ball(20, [0.1, 0, 0], 0.05)],
                             [ball(10, [-0.07071068, -0.07071068, 0], 0.149995)])
        let gap = try XCTUnwrap(narrow.fit(input, axis: axis, maximumRadians: 1, clearanceMetres: 0))
        XCTAssertTrue((0.76...0.79).contains(gap.radians))
        XCTAssertGreaterThanOrEqual(gap.minimumGapMetres, 0)
        XCTAssertNil(narrow.fit(input, axis: axis, maximumRadians: 1, clearanceMetres: 0.00001))
    }

    func testAnatomicalLimitCheckedBeforeAndAfterSwing() throws {
        let limit = try XCTUnwrap(SkeletalBody.JointLimit(jointID: 20, localAxis: axis,
            twistRadians: [-0.15, 0.15], maximumSwingRadians: 0.05))
        let profile = try body(limits: [limit])
        let solver = try fit(profile, [ball(20, unit)], [ball(10, unit)])
        let input = profile.skeleton.restPose
        XCTAssertNil(solver.fit(input, axis: axis, maximumRadians: 1, clearanceMetres: 0.05))
        var locals = input.locals
        locals[1] = try XCTUnwrap(.init(rotationXYZW: simd_quatf(angle: 0.4, axis: axis).vector))
        let outside = try XCTUnwrap(profile.skeleton.pose(localTransforms: locals))
        XCTAssertNil(solver.fit(outside, axis: axis, maximumRadians: 1, clearanceMetres: 0))
        XCTAssertNotNil(solver.fit(input, axis: axis, maximumRadians: 1, clearanceMetres: 0.01))
    }

    func testBoundariesAndInvalidInputsDoNotPoisonRetry() throws {
        let profile = try body()
        let input = profile.skeleton.restPose
        for r: Float in [-1, 0, 0.00009, 2.01, .nan, .infinity] {
            XCTAssertNil(Sphere(jointID: 20, localCenter: unit, radiusMetres: r))
        }
        for offset: Float in [-10.1, .nan, .infinity] {
            XCTAssertNil(Sphere(jointID: 20, localCenter: [1, offset, 0], radiusMetres: 1))
        }
        func bind(_ mover: UInt32, _ other: UInt32, pivot: UInt32 = 20, count: Int = 1,
                  obstacles: Int = 1) throws -> SkeletalClearance? {
            try SkeletalClearance(body: profile, pivotJointID: pivot,
                moving: Array(repeating: ball(mover, unit), count: count),
                obstacles: Array(repeating: ball(other, unit), count: obstacles))
        }
        XCTAssertNil(try bind(30, 10, pivot: 40))
        XCTAssertNil(try bind(30, 10, pivot: 99))
        XCTAssertNil(try bind(10, 30))
        XCTAssertNil(try bind(30, 20))
        XCTAssertNil(try bind(20, 30))
        XCTAssertNil(try bind(30, 50))
        XCTAssertNil(try bind(30, 99))
        XCTAssertNil(try bind(99, 10))
        for n in [0, 17] {
            XCTAssertNil(try bind(30, 10, count: n))
            XCTAssertNil(try bind(30, 10, obstacles: n))
        }
        let solver = try XCTUnwrap(bind(30, 10, count: 16, obstacles: 16))
        let other = try XCTUnwrap(Skeleton(id: 8, joints: profile.skeleton.joints, maximumJoints: 5))
        XCTAssertNil(solver.fit(other.restPose, axis: axis, maximumRadians: 1, clearanceMetres: 0))
        for value: Float in [-0.01, 2, .infinity, .nan] {
            XCTAssertNil(solver.fit(input, axis: axis, maximumRadians: value, clearanceMetres: 0))
            XCTAssertNil(solver.fit(input, axis: axis, maximumRadians: 1, clearanceMetres: value))
        }
        for v: V in [.zero, [0, 0, 2], [.nan, 0, 0]] {
            XCTAssertNil(solver.fit(input, axis: v, maximumRadians: 1, clearanceMetres: 0))
        }
        for invalid in [Skeleton.Transform(scale: [1, 1, 1.01]), .init(translation: [0, 0, 11])] {
            var locals = input.locals
            locals[1] = try XCTUnwrap(invalid)
            let pose = try XCTUnwrap(profile.skeleton.pose(localTransforms: locals))
            XCTAssertNil(solver.fit(pose, axis: axis, maximumRadians: 1, clearanceMetres: 0))
        }
        XCTAssertNotNil(solver.fit(input, axis: axis, maximumRadians: 1, clearanceMetres: 0))
    }

    func testStoredQuaternionCannotRoundPastTheSwingLimit() throws {
        let profile = try body()
        let rest = profile.skeleton.restPose
        let solver = try fit(profile, [ball(20, unit, 0.125)], [ball(10, unit, 0.125)])
        // This limit is just above the mathematical first opening.
        // The candidate Float pose clears the obstacle but exceeds the cap.
        let limit: Float = 0.2506556808948517
        XCTAssertNil(solver.fit(rest, axis: axis, maximumRadians: limit, clearanceMetres: 0))
        let accepted = try XCTUnwrap(solver.fit(rest, axis: axis, maximumRadians: 0.251, clearanceMetres: 0))
        let stored = SIMD4<Double>(accepted.pose.locals[1].rotationXYZW)
        XCTAssertEqual(accepted.radians, Float(2 * atan2(abs(stored.z), abs(stored.w))))
        var locals = rest.locals
        locals[1] = try XCTUnwrap(.init(rotationXYZW: [0,0,0.6,0.8]))
        let offset = try XCTUnwrap(profile.skeleton.pose(localTransforms: locals))
        let tiny = try fit(profile, [ball(20, unit)], [ball(10, [0.39999989,0.92499995,0])])
        XCTAssertNil(tiny.fit(offset, axis: axis, maximumRadians: 8e-8, clearanceMetres: 0))
        let retry = try XCTUnwrap(tiny.fit(offset, axis: axis, maximumRadians: 0.002, clearanceMetres: 0))
        let q = SIMD4<Double>(retry.pose.locals[1].rotationXYZW)
        let p = SIMD4<Double>(offset.locals[1].rotationXYZW)
        let change = 2 * (atan2(q.z, q.w) - atan2(p.z, p.w))
        XCTAssertEqual(retry.radians, Float(change), accuracy: 1e-12)
    }
}
