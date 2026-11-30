import AegisCore
import simd
import XCTest

final class SkeletalClipTests: XCTestCase {
    private func skeleton() throws -> Skeleton {
        let root = try XCTUnwrap(Skeleton.Transform())
        let local = try XCTUnwrap(Skeleton.Transform(translation: [0, 1, 0]))
        return try XCTUnwrap(Skeleton(id: 6, joints: [
            .init(id: 1, parentIndex: nil, restLocal: root),
            .init(id: 2, parentIndex: 0, restLocal: local)
        ], maximumJoints: 2))
    }

    func testClampsSparseTracksAndSamplesTRSUsingShortestRotation() throws {
        let skeleton = try skeleton()
        let start = try XCTUnwrap(Skeleton.Transform())
        let half = Float.pi / 4
        // Negating the endpoint quaternion preserves its orientation. A shortest-arc
        // interpolator must still rotate +45 degrees at the midpoint.
        let end = try XCTUnwrap(Skeleton.Transform(translation: [2, 0, 0], rotationXYZW: [0, 0, -sin(half), -cos(half)],
                                                    scale: [3, 1, 1]))
        let track = SkeletalClip.Track(jointIndex: 0, keyframes: [
            .init(timeSeconds: 0.5, transform: start), .init(timeSeconds: 1.5, transform: end)
        ])
        let clip = try XCTUnwrap(SkeletalClip(skeleton: skeleton, durationSeconds: 2, tracks: [track], maximumKeyframes: 2))
        XCTAssertEqual(clip.keyframeCount, 2)
        XCTAssertEqual(clip.sample(at: -8)?.locals[0], start)
        XCTAssertEqual(clip.sample(at: 8)?.locals[0], end)
        let pose = try XCTUnwrap(clip.sample(at: 1))
        XCTAssertEqual(pose.skeletonID, skeleton.id)
        XCTAssertEqual(pose.locals[1], skeleton.restPose.locals[1])
        XCTAssertEqual(pose.locals[0].translation, [1, 0, 0])
        XCTAssertEqual(pose.locals[0].scale, [2, 1, 1])
        let globals = try XCTUnwrap(skeleton.globalMatrices(for: pose))
        let point = globals[0] * SIMD4<Float>(1, 0, 0, 1)
        XCTAssertEqual(point.x, 1 + sqrt(2), accuracy: 0.00001)
        XCTAssertEqual(point.y, sqrt(2), accuracy: 0.00001)
    }

    func testLoopsNegativeAndExactTimesAndRejectsNonfiniteInput() throws {
        let skeleton = try skeleton()
        let transforms = try [Float(0), 1, 3, 4].map { try XCTUnwrap(Skeleton.Transform(translation: [$0, 0, 0])) }
        let keys = zip([0.0, 0.5, 1.5, 2.0], transforms).map { SkeletalClip.Keyframe(timeSeconds: $0, transform: $1) }
        let track = SkeletalClip.Track(jointIndex: 0, keyframes: keys)
        let clip = try XCTUnwrap(SkeletalClip(skeleton: skeleton, durationSeconds: 2, tracks: [track], maximumKeyframes: 4))
        XCTAssertEqual(clip.sample(at: 2, wrap: .loop)?.locals[0], transforms[0])
        XCTAssertEqual(clip.sample(at: 2.5, wrap: .loop)?.locals[0], transforms[1])
        XCTAssertEqual(clip.sample(at: -0.5, wrap: .loop)?.locals[0], transforms[2])
        XCTAssertEqual(clip.sample(at: 1)?.locals[0].translation.x, 2)
        XCTAssertNil(clip.sample(at: .nan))
        XCTAssertNil(clip.sample(at: .infinity, wrap: .loop))
    }

    func testRejectsInvalidTimelinesDuplicateTracksAndBudgetExcess() throws {
        let skeleton = try skeleton()
        let transform = try XCTUnwrap(Skeleton.Transform())
        func track(_ times: [Double], index: Int = 0) -> SkeletalClip.Track {
            .init(jointIndex: index, keyframes: times.map { .init(timeSeconds: $0, transform: transform) })
        }
        func clip(_ tracks: [SkeletalClip.Track], duration: Double = 2, limit: Int = 2) -> SkeletalClip? {
            SkeletalClip(skeleton: skeleton, durationSeconds: duration, tracks: tracks, maximumKeyframes: limit)
        }
        for times: [Double] in [[], [-1], [.nan], [.infinity], [3], [0, 0], [1, 0], [0, 1, 2]] {
            XCTAssertNil(clip([track(times)]))
        }
        XCTAssertNil(clip([track([0], index: 2)]))
        XCTAssertNil(clip([track([0]), track([1])]))
        XCTAssertNil(clip([track([0, 1]), track([1], index: 1)]))
        XCTAssertNil(clip([track([0])], duration: 0))
        XCTAssertNil(clip([track([0])], duration: .infinity))
        XCTAssertNotNil(clip([track([1]), track([1], index: 1)]))
    }
}
