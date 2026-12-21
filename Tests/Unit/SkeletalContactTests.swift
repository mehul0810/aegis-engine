import AegisCore
import simd
import XCTest

final class SkeletalContactTests: XCTestCase {
    typealias V = SIMD3<Float>
    typealias Contact = SkeletalBody.Contact

    // Two branches with independent shoulders and a shared translated parent.
    private func makeBody(_ id: UInt64 = 5) throws -> SkeletalBody {
        var joints = [Skeleton.Joint]()
        func add(_ parent: Int?, _ point: V) throws {
            let rest = try XCTUnwrap(Skeleton.Transform(translation: point))
            joints.append(.init(id: UInt32(joints.count + 30), parentIndex: parent, restLocal: rest))
        }
        try add(nil, [0,1,0])
        for sign: Float in [-1,1] {
            try add(0, [sign,0,0])
            try add(joints.count-1, [0,-0.3,0])
            try add(joints.count-1, [0,-0.3,0])
        }
        let rig = try XCTUnwrap(Skeleton(id: id, joints: joints, maximumJoints: 7))
        let markers = [33,36,32,30].map {
            SkeletalBody.Landmark(id: UInt32($0+100), jointID: UInt32($0),
                                  localPoint: [0.1,0,0], localAxis: [1,0,0])
        }
        return try XCTUnwrap(SkeletalBody(version: 1, skeletonID: id, skeleton: rig, source: .authored,
            kilograms: 1, segments: [.init(jointID: 30, kilograms: 1, localCenter: .zero)], landmarks: markers))
    }

    private func contact(_ id: UInt32, _ target: V) throws -> Contact {
        let rotation = simd_quatf(angle: .pi/2, axis: V(0,0,1))
        return try XCTUnwrap(Contact(landmarkID: id, target: target, orientationXYZW: rotation.vector,
                                     bendDirection: [0,0,1]))
    }

    private func fit(_ body: SkeletalBody, _ targets: [Contact]) -> Skeleton.Pose? {
        body.fitting(body.skeleton.restPose, contacts: targets, positionToleranceMetres: 0.00001,
                     angleToleranceRadians: 0.00001)
    }

    func testMovingPairTracksRotatedOffsetsAndRecoversAfterMiss() throws {
        let body = try makeBody()
        for tick in 0...60 {
            let z = Float(tick) / 300
            let left = try contact(133, [-1,0.7,z])
            let right = try contact(136, [1,0.7,z])
            let far = try contact(136, [1,0.1,z])
            XCTAssertNil(fit(body, [left,far]))
            let pose = try XCTUnwrap(fit(body, [left,right]))
            XCTAssertEqual(pose.locals, fit(body, [right,left])?.locals)
            XCTAssertEqual(pose.locals[0], body.skeleton.restPose.locals[0])
            let sample = try XCTUnwrap(body.sample(pose))
            for (index, request) in [(3,left),(6,right)] {
                let palm = try XCTUnwrap(sample.landmarks[request.landmarkID])
                XCTAssertLessThan(simd_distance(palm.point, request.target), 0.00001)
                XCTAssertLessThan(simd_distance(palm.axis, [0,1,0]), 0.00001)
                XCTAssertEqual(sample.globals[index].columns.3.y, 0.6, accuracy: 0.00001)
            }
        }
    }

    func testClampedReachRespectsToleranceAndLeavesOtherBranchAlone() throws {
        let body = try makeBody()
        let left = try contact(133, [-1,0.498,0])
        XCTAssertNil(fit(body, [left]))
        let pose = try XCTUnwrap(body.fitting(body.skeleton.restPose, contacts: [left],
            positionToleranceMetres: 0.003, angleToleranceRadians: 0.001))
        XCTAssertEqual(pose.locals.suffix(3), body.skeleton.restPose.locals.suffix(3))
        let palm = try XCTUnwrap(body.sample(pose)?.landmarks[133])
        XCTAssertEqual(simd_distance(palm.point, left.target), 0.002, accuracy: 0.00001)
    }

    func testExactContactRejectsAResidualWhoseFloatSquareUnderflows() throws {
        let root = try XCTUnwrap(Skeleton.Transform(translation: [-1,1,0]))
        let link = try XCTUnwrap(Skeleton.Transform(translation: [0,-0.5,0]))
        let rig = try XCTUnwrap(Skeleton(id: 8, joints: [
            .init(id: 1, parentIndex: nil, restLocal: root),
            .init(id: 2, parentIndex: 0, restLocal: link),
            .init(id: 3, parentIndex: 1, restLocal: link)
        ], maximumJoints: 3))
        let body = try XCTUnwrap(SkeletalBody(version: 1, skeletonID: 8, skeleton: rig, source: .authored,
            kilograms: 1, segments: [.init(jointID: 1, kilograms: 1, localCenter: .zero)],
            landmarks: [.init(id: 7, jointID: 3, localPoint: [1,0,0], localAxis: [1,0,0])]))
        for x: Float in [0, 1e-25] {
            let request = try XCTUnwrap(Contact(landmarkID: 7, target: [x,0,0], orientationXYZW: [0,0,0,1],
                                                bendDirection: [0,0,1]))
            let exact = body.fitting(rig.restPose, contacts: [request], positionToleranceMetres: 0, angleToleranceRadians: 0)
            XCTAssertEqual(exact != nil, x == 0)
        }
    }

    func testRejectsInvalidInputsAndDependentChains() throws {
        let body = try makeBody()
        let left = try contact(133, [-1,0.7,0])
        let right = try contact(136, [1,0.7,0])
        let elbow = try contact(132, [-1,0.8,0])
        let rest = body.skeleton.restPose
        for list in [[], [left,left], [left,right,left], [try contact(130,.zero)], [try contact(0,.zero)]] {
            XCTAssertNil(fit(body, list))
        }
        // The elbow chain drives the shared parent, even with permissive tolerances.
        for list in [[elbow,right],[right,elbow]] {
            XCTAssertNil(body.fitting(rest, contacts: list, positionToleranceMetres: 10, angleToleranceRadians: .pi))
        }
        XCTAssertNil(body.fitting(try makeBody(6).skeleton.restPose, contacts: [left],
                                  positionToleranceMetres: 1, angleToleranceRadians: 1))
        var locals = rest.locals
        locals[6] = try XCTUnwrap(Skeleton.Transform(scale: [1,1,2]))
        XCTAssertNil(body.fitting(try XCTUnwrap(body.skeleton.pose(localTransforms: locals)), contacts: [left],
                                  positionToleranceMetres: 1, angleToleranceRadians: 1))
        for bad: Float in [-1,.nan,.infinity] {
            XCTAssertNil(body.fitting(rest, contacts: [left], positionToleranceMetres: bad, angleToleranceRadians: 1))
            XCTAssertNil(body.fitting(rest, contacts: [left], positionToleranceMetres: 1, angleToleranceRadians: bad))
        }
        XCTAssertNil(Contact(landmarkID: 133, target: .zero, orientationXYZW: .zero, bendDirection: .zero))
        XCTAssertNil(Contact(landmarkID: 133, target: [.nan,0,0], orientationXYZW: left.orientationXYZW, bendDirection: .zero))
        XCTAssertNil(Contact(landmarkID: 133, target: .zero, orientationXYZW: left.orientationXYZW, bendDirection: [0,.infinity,0]))
        XCTAssertNotNil(fit(body, [left]))
    }
}
