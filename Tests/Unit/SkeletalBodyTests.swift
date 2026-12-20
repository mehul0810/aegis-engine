import AegisCore
import simd
import XCTest

final class SkeletalBodyTests: XCTestCase {
    private func rig(_ id: UInt64 = 7) throws -> Skeleton {
        let root = try XCTUnwrap(Skeleton.Transform(translation: [1, 2, 0]))
        let arm = try XCTUnwrap(Skeleton.Transform(translation: [2, 0, 0]))
        return try XCTUnwrap(Skeleton(id: id, joints: [
            .init(id: 40, parentIndex: nil, restLocal: root),
            .init(id: 20, parentIndex: 0, restLocal: arm)
        ], maximumJoints: 2))
    }

    private let base = SkeletalBody.Segment(jointID: 40, kilograms: 3, localCenter: .zero)
    private let tip = SkeletalBody.Segment(jointID: 20, kilograms: 1, localCenter: [1, 0, 0])
    private let point = SkeletalBody.Landmark(id: 90, jointID: 20, localPoint: [2, 0, 0], localAxis: [1, 0, 0])

    func testOffsetRotationAndUnequalMassHaveIndependentAnalyticResults() throws {
        let skeleton = try rig()
        let body = try XCTUnwrap(SkeletalBody(version: 1, skeletonID: 7, skeleton: skeleton, source: .authored,
                                             kilograms: 4, segments: [base, tip], landmarks: [point]))
        let rest = try XCTUnwrap(body.sample(skeleton.restPose))
        XCTAssertEqual(rest.centerOfMass, [1.75, 2, 0])
        XCTAssertEqual(rest.landmarks[90]?.point, [5, 2, 0])
        var locals = skeleton.restPose.locals
        locals[1] = try XCTUnwrap(.init(translation: [2, 0, 0],
                                         rotationXYZW: simd_quatf(angle: .pi / 2, axis: [0, 0, 1]).vector))
        let sample = try XCTUnwrap(body.sample(XCTUnwrap(skeleton.pose(localTransforms: locals))))
        let mark = try XCTUnwrap(sample.landmarks[90])
        XCTAssertLessThan(simd_distance(mark.point, [3, 4, 0]), 1e-5)
        XCTAssertLessThan(simd_distance(mark.axis, [0, 1, 0]), 1e-5)
        XCTAssertLessThan(simd_distance(sample.centerOfMass, [1.5, 2.25, 0]), 1e-5)
        XCTAssertNil(body.sample(try rig(8).restPose))
        locals[1] = try XCTUnwrap(.init(scale: [2, 1, 1]))
        XCTAssertNil(body.sample(try XCTUnwrap(skeleton.pose(localTransforms: locals))))
        XCTAssertEqual(body.sample(skeleton.restPose)?.centerOfMass, rest.centerOfMass)
    }

    func testRejectsBadIdentityMissingJointsMassAndAxes() throws {
        let skeleton = try rig()
        func bind(_ segments: [SkeletalBody.Segment], _ markers: [SkeletalBody.Landmark],
                  version: Int = 1, id: UInt64 = 7, total: Double = 4) -> SkeletalBody? {
            .init(version: version, skeletonID: id, skeleton: skeleton, source: .authored,
                  kilograms: total, segments: segments, landmarks: markers)
        }
        let parts = [tip, base]
        XCTAssertNil(bind(parts, [point], version: 2))
        XCTAssertNil(bind(parts, [point], id: 1))
        XCTAssertNil(bind(parts, [point], total: 3))
        XCTAssertNil(bind(parts, [point], total: .infinity))
        XCTAssertNil(bind([tip, tip], [point], total: 2))
        XCTAssertNil(bind([.init(jointID: 40, kilograms: 4, localCenter: [.nan, 0, 0])], [point]))
        XCTAssertNil(bind([.init(jointID: 1, kilograms: 4, localCenter: .zero)], [point]))
        XCTAssertNil(bind([.init(jointID: 20, kilograms: -1, localCenter: .zero),
                           .init(jointID: 40, kilograms: 5, localCenter: .zero)], [point]))
        XCTAssertNil(bind(parts, []))
        XCTAssertNil(bind(parts, [point, point]))
        XCTAssertNil(bind(parts, [.init(id: 10, jointID: 1, localPoint: .zero, localAxis: [0, 1, 0])]))
        for axis: SIMD3<Float> in [.zero, [0, 2, 0], [.infinity, 0, 0], [0, 0, .nan]] {
            XCTAssertNil(bind(parts, [.init(id: 1, jointID: 40, localPoint: .zero, localAxis: axis)]))
        }
        let markers: [SkeletalBody.Landmark] = (0...256).map {
            .init(id: UInt32($0), jointID: 20, localPoint: .zero, localAxis: [0, 1, 0])
        }
        XCTAssertNil(bind(parts, markers))
        XCTAssertNotNil(bind(parts, Array(markers.dropLast())))
    }
}
