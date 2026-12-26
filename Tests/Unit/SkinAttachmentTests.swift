import AegisCore
import simd
import XCTest

final class SkinAttachmentTests: XCTestCase {
    private func binding(full: Bool = false, id: UInt64 = 1) throws -> SkinBinding {
        let joints = (0..<5).map {
            Skeleton.Joint(id: UInt32($0+7), parentIndex: $0 == 0 ? nil : $0-1, restLocal: .init()!)
        }
        let rig = try XCTUnwrap(Skeleton(id: id, joints: joints, maximumJoints: 5))
        let vertices = [SIMD3<Float>(0,0,0),[0.01,0.02,0],[0,0.04,0]].map {
            SceneMesh.Vertex(position: $0, normal: [0,0,1])
        }
        let mesh = try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0,1,2], linearColor: .one))
        let weights = try XCTUnwrap(SkinBinding.Influences(jointIndices: [0,1,2,3],
            weights: full ? [0.25,0.25,0.25,0.25] : [0.5,0.5,0,0]))
        return try XCTUnwrap(SkinBinding(skeleton: rig, mesh: mesh, influences: Array(repeating: weights,count: 3)))
    }

    func testTurningHeadCarriesRigidDetailsAndPreservesNeckSeam() throws {
        let source = try binding()
        let fitted = try XCTUnwrap(source.anchoring(to: 11,from: .zero,along: [0,5,0],transitionMetres: 0.04))
        XCTAssertEqual(fitted.influences[0],source.influences[0])
        XCTAssertEqual(fitted.influences[1].weights,[0.25,0.25,0.5,0])
        XCTAssertEqual(fitted.influences[2].weights,[1,0,0,0])
        var locals = source.skeleton.restPose.locals
        let turn = simd_quatf(angle: 0.57,axis: [0,0,1])
        locals[4] = try XCTUnwrap(.init(rotationXYZW: turn.vector))
        let pose = try XCTUnwrap(source.skeleton.pose(localTransforms: locals))
        let before = try XCTUnwrap(source.linearPositions(for: pose))
        let after = try XCTUnwrap(fitted.linearPositions(for: pose))
        XCTAssertGreaterThan(simd_distance(before[2],after[2]),0.02)
        for i in 0..<3 {
            let v = source.mesh.vertices[i].position
            let expected = v + (turn.act(v)-v)*Float(i)*0.5
            XCTAssertLessThan(simd_distance(after[i],SIMD3<Double>(expected)),0.000_001)
        }
        XCTAssertEqual(fitted.linearPositions(for: source.skeleton.restPose),before)
    }

    func testWristTransitionLeavesUnselectedDigitsAndOppositeArmUntouched() throws {
        let original = try binding(full: true)
        func wrist(_ indices: Set<Int>, _ joint: UInt32 = 8) -> SkinBinding? {
            original.anchoring(to: joint, from: .zero, along: [0,1,0], transitionMetres: 0.04, at: indices)
        }
        XCTAssertNil(wrist([]))
        XCTAssertNil(wrist([-1,1]))
        XCTAssertNil(wrist([1,3]))
        XCTAssertNil(wrist([1],11)) // no fifth joint
        let selected = try XCTUnwrap(wrist([1]))
        XCTAssertEqual(selected.influences[0], original.influences[0])
        XCTAssertEqual(selected.influences[1].weights, [0.125,0.625,0.125,0.125])
        XCTAssertEqual(selected.influences[2], original.influences[2])
        let distal = try XCTUnwrap(wrist([2],11))
        XCTAssertEqual(distal.influences[1],original.influences[1])
        XCTAssertEqual(distal.influences[2].jointIndices.x,4)
        XCTAssertEqual(distal.influences[2].weights.x,1)
    }

    func testGarmentWeightTransferIsLocalAndCoalescesExistingTarget() throws {
        let source = try binding(full: true)
        XCTAssertNil(source.redirecting([8],to: 7,at: [0,3]))
        XCTAssertNil(source.redirecting([8,9],to: 9,at: [1]))
        XCTAssertNil(source.redirecting([8,99],to: 7,at: [1]))
        XCTAssertNil(source.redirecting([8],to: 99,at: [1]))
        let fixed = try XCTUnwrap(source.redirecting([9,10],to: 8,at: [0,2]))
        XCTAssertEqual(fixed.influences[1],source.influences[1])
        XCTAssertEqual(fixed.influences[0].weights,[0.25,0.75,0,0])
        var locals = source.skeleton.restPose.locals
        locals[2] = try XCTUnwrap(.init(translation: [0.32,0,0]))
        let raised = try XCTUnwrap(source.skeleton.pose(localTransforms: locals))
        let original = try XCTUnwrap(source.linearPositions(for: raised))
        let result = try XCTUnwrap(fixed.linearPositions(for: raised))
        XCTAssertEqual(original[1],result[1])
        XCTAssertEqual(result[0].x,0,accuracy: 0.000_001)
        XCTAssertEqual(result[2].x,0,accuracy: 0.000_001)
        XCTAssertEqual(original[0].x,0.16,accuracy: 0.000_001)
    }

    func testMergingFourWeightsCannotRoundTheFinalLaneAboveOne() throws {
        let base = try binding(full: true)
        let row = try XCTUnwrap(SkinBinding.Influences(jointIndices: [0,1,2,3],weights: [0.01,0.02,0.52,0.45]))
        let src = try XCTUnwrap(SkinBinding(skeleton: base.skeleton,mesh: base.mesh,influences: [row,row,row]))
        let merged = try XCTUnwrap(src.redirecting([8,9,10],to: 7,at: [0]))
        XCTAssertEqual(merged.influences[0].weights, [1,0,0,0])
    }

    func testFullRowDoesNotLoseAnInfluenceAndInvalidRequestIsRecoverable() throws {
        let source = try binding(full: true)
        func fit(_ id: UInt32 = 11,_ axis: SIMD3<Float> = [0,1,0],_ width: Float = 0.04) -> SkinBinding? {
            source.anchoring(to: id,from: .zero,along: axis,transitionMetres: width)
        }
        XCTAssertNil(fit())
        XCTAssertNil(fit(15))
        XCTAssertNil(fit(8,.zero))
        XCTAssertNil(fit(8,[0,.infinity,0]))
        XCTAssertNil(fit(8,[0,1,0],.nan))
        XCTAssertNil(try source.linearPositions(for: binding(id: 4).skeleton.restPose))
        let result = try XCTUnwrap(fit(8))
        XCTAssertEqual(result.influences[1].weights,[0.125,0.625,0.125,0.125])
        XCTAssertEqual(result.influences[1].jointIndices,[0,1,2,3])
        XCTAssertNotNil(result.linearPositions(for: source.skeleton.restPose))
    }
}
