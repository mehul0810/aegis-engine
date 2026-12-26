import AegisCore
import simd
import XCTest

final class SkeletalStanceTests: XCTestCase {
    func testRaisedStepAndLowerSupportWithOffsetSoleAreSolvedTogether() throws {
        typealias Joint = Skeleton.Joint
        var joints = [Joint(id: 0,parentIndex: nil,restLocal: .init(translation: [0,0.84,0])!)]
        for side: Float in [-1,1] {
            let i = joints.count
            for (j,offset) in [SIMD3<Float>(side*0.12,0,0),[0,-0.4,0.05],[0,-0.4,-0.05]].enumerated() {
                joints.append(Joint(id: UInt32(i+j),parentIndex: j == 0 ? 0 : i+j-1,
                                    restLocal: .init(translation: offset)!))
            }
        }
        let rig = try XCTUnwrap(Skeleton(id: 3,joints: joints,maximumJoints: 7))
        let sole = SIMD3<Float>(0,-0.04,0.05)
        let body = try XCTUnwrap(SkeletalBody(version: 1,skeletonID: rig.id,skeleton: rig,source: .authored,
            kilograms: 70,segments: [.init(jointID: 0,kilograms: 70,localCenter: .zero)],
            landmarks: [UInt32(3),6].map { .init(id: $0,jointID: $0,localPoint: sole,localAxis: [0,1,0]) }))
        func contact(_ id: UInt32,_ goal: SIMD3<Float>, _ pitch: Float = 0) throws -> SkeletalBody.Contact {
            try XCTUnwrap(.init(landmarkID: id,target: goal,
                                orientationXYZW: simd_quatf(angle: pitch,axis: [1,0,0]).vector,bendDirection: [0,0,1]))
        }
        let left = try contact(3,[-0.12,-0.03,0.05])
        let right = try contact(6,[0.12,0.095,0.21],0.12)
        func solve(_ goals: [SkeletalBody.Contact], limit: Float = 0.08) -> SkeletalBody.Stance? {
            body.fittingStance(rig.restPose,contacts: goals,horizontalShiftMetres: [0.02,0.01],
                reserveMetres: 0.013,maximumDropMetres: limit,positionToleranceMetres: 0.001,
                angleToleranceRadians: 0.001)
        }
        XCTAssertNil(solve([left,right],limit: 0.01))
        XCTAssertNil(solve([left,left]))
        XCTAssertNil(try solve([right,contact(3,[1,0,0])]))
        XCTAssertNil(try solve([left,contact(9,[0,0,0])]))
        XCTAssertNil(solve([],limit: .nan))
        // Both legs fit on their own. Lowering the hips to the deep step
        // puts the other ankle above its hip and consumes its reach reserve.
        let deep = try contact(3,[-0.12,-0.23,0.05])
        let high = try contact(6,[0.906,0.79,0.06])
        XCTAssertNotNil(solve([deep],limit: 0.35))
        XCTAssertNotNil(solve([high],limit: 0.35))
        XCTAssertNil(solve([deep,high],limit: 0.35))
        XCTAssertNil(solve([high,deep],limit: 0.35))
        let fit = try XCTUnwrap(solve([right,left]))
        XCTAssertLessThan(fit.rootOffsetMetres.y,-0.03)
        XCTAssertGreaterThan(fit.rootOffsetMetres.y,-0.05)
        let sample = try XCTUnwrap(body.sample(fit.pose))
        for goal in [right,left] {
            let p = try XCTUnwrap(sample.landmarks[goal.landmarkID])
            XCTAssertLessThan(simd_distance(p.point,goal.target),0.001)
            let axis = simd_quatf(vector: goal.orientationXYZW).act([0,1,0])
            XCTAssertLessThan(simd_distance(p.axis,axis),0.001)
        }
        XCTAssertEqual(solve([left,right])?.pose.locals,fit.pose.locals)
    }
}
