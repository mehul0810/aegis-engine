import AegisCore
import simd
import XCTest

final class SkeletonTests: XCTestCase {
    func testInterruptedArmFadesWithoutReplacingLiveSiblings() throws {
        let rest = try XCTUnwrap(Skeleton.Transform())
        let parents: [Int?] = [nil,0,0,1,2,3,nil]
        let joints = parents.enumerated().map { Skeleton.Joint(id: UInt32($0), parentIndex: $1, restLocal: rest) }
        let rig = try XCTUnwrap(Skeleton(id: 7, joints: joints, maximumJoints: 7))
        let live = try XCTUnwrap(Skeleton.Transform(translation: [1,0,0]))
        let held = try XCTUnwrap(Skeleton.Transform(translation: [3,0,0]))
        let gait = try XCTUnwrap(rig.pose(localTransforms: Array(repeating: live, count: 7)))
        let reach = try XCTUnwrap(rig.pose(localTransforms: Array(repeating: held, count: 7)))
        for w: Float in [1,0.5,0] {
            let pose = try XCTUnwrap(rig.blendedPose(from: gait, to: reach, subtreeRoot: 1, weight: w))
            for index in [1,3,5] { XCTAssertEqual(pose.locals[index].translation.x, 1+2*w) }
            for index in [0,2,4,6] { XCTAssertEqual(pose.locals[index], live) }
        }
        for bad in [-1,7] {
            XCTAssertNil(rig.blendedPose(from: gait, to: reach, subtreeRoot: bad, weight: 0.5))
        }
        XCTAssertNil(rig.blendedPose(from: gait, to: reach, subtreeRoot: 0, weight: .nan))
        let other = try XCTUnwrap(Skeleton(id: 8, joints: joints, maximumJoints: 7))
        XCTAssertNil(rig.blendedPose(from: gait, to: other.restPose, subtreeRoot: 1, weight: 0))
    }

    func testEquivalentSubtreeRotationsPreserveBindWithoutHidingMotion() throws {
        let q = SIMD4<Float>(0, 0.1534, 0, 0.9881)
        let a = try XCTUnwrap(Skeleton.Transform(rotationXYZW: q))
        let b = try XCTUnwrap(Skeleton.Transform(rotationXYZW: -q))
        XCTAssertEqual(a.rotationXYZW, -b.rotationXYZW)
        let rig = try XCTUnwrap(Skeleton(id: 2, joints: [
            .init(id: 1, parentIndex: nil, restLocal: a)
        ], maximumJoints: 1))
        let target = try XCTUnwrap(rig.pose(localTransforms: [b]))
        for weight: Float in [0, 0.25, 0.5, 0.9, 1] {
            let pose = try XCTUnwrap(rig.blendedPose(from: rig.restPose, to: target, subtreeRoot: 0, weight: weight))
            XCTAssertEqual(pose.locals[0], weight == 1 ? b : a)
        }
        for (position, scale): (SIMD3<Float>, SIMD3<Float>) in [([2, 0, 0], .one), (.zero, [1, 3, 1])] {
            let moving = try XCTUnwrap(Skeleton.Transform(translation: position, rotationXYZW: -q, scale: scale))
            let goal = try XCTUnwrap(rig.pose(localTransforms: [moving]))
            let half = try XCTUnwrap(rig.blendedPose(from: rig.restPose, to: goal, subtreeRoot: 0, weight: 0.5))
            XCTAssertEqual(half.locals[0].translation, position * 0.5)
            XCTAssertEqual(half.locals[0].scale, (.one + scale) * 0.5)
        }
    }

    func testSubtreeRejectsOverflowEvenWithTwoValidInputs() throws {
        let zero = try XCTUnwrap(Skeleton.Transform())
        let far = try XCTUnwrap(Skeleton.Transform(translation: [.greatestFiniteMagnitude,0,0]))
        let rig = try XCTUnwrap(Skeleton(id: 3, joints: [
            .init(id: 5, parentIndex: nil, restLocal: zero), .init(id: 6, parentIndex: 0, restLocal: zero)
        ], maximumJoints: 2))
        let a = try XCTUnwrap(rig.pose(localTransforms: [far,zero]))
        let b = try XCTUnwrap(rig.pose(localTransforms: [zero,far]))
        XCTAssertNotNil(rig.globalMatrices(for: a))
        XCTAssertNotNil(rig.globalMatrices(for: b))
        XCTAssertNil(rig.blendedPose(from: a, to: b, subtreeRoot: 1, weight: 1))
        XCTAssertEqual(rig.blendedPose(from: a, to: b, subtreeRoot: 1, weight: 0)?.locals, a.locals)
    }

    func testRestAndAnimatedPoseRespectParentAndInverseBind() throws {
        let root = try XCTUnwrap(Skeleton.Transform())
        let child = try XCTUnwrap(Skeleton.Transform(translation: [1, 0, 0]))
        let skeleton = try XCTUnwrap(Skeleton(id: 1, joints: [
            .init(id: 10, parentIndex: nil, restLocal: root),
            .init(id: 20, parentIndex: 0, restLocal: child)
        ], maximumJoints: 2))
        let rest = try XCTUnwrap(skeleton.skinningMatrices(for: skeleton.restPose))
        XCTAssertEqual(rest[0], matrix_identity_float4x4)
        XCTAssertEqual(rest[1], matrix_identity_float4x4)

        let halfTurn = Float.pi / 4
        let turned = try XCTUnwrap(Skeleton.Transform(translation: [2, 0, 0],
                                                       rotationXYZW: [0, 0, sin(halfTurn), cos(halfTurn)]))
        let pose = try XCTUnwrap(skeleton.pose(localTransforms: [turned, child]))
        let global = try XCTUnwrap(skeleton.globalMatrices(for: pose))
        XCTAssertEqual(global[1].columns.3.x, 2, accuracy: 0.00001)
        XCTAssertEqual(global[1].columns.3.y, 1, accuracy: 0.00001)

        let skin = try XCTUnwrap(skeleton.skinningMatrices(for: pose))
        let posedVertex = skin[1] * SIMD4<Float>(2, 0, 0, 1)
        XCTAssertEqual(posedVertex.x, 2, accuracy: 0.00001)
        XCTAssertEqual(posedVertex.y, 2, accuracy: 0.00001)
    }

    func testRejectsMalformedHierarchyAndMismatchedPose() throws {
        let transform = try XCTUnwrap(Skeleton.Transform())
        let root = Skeleton.Joint(id: 1, parentIndex: nil, restLocal: transform)
        let child = Skeleton.Joint(id: 2, parentIndex: 0, restLocal: transform)
        let valid = [root, child]
        XCTAssertNil(Skeleton(id: 10, joints: valid, maximumJoints: 1))
        XCTAssertNil(Skeleton(id: 10, joints: [], maximumJoints: 2))
        XCTAssertNil(Skeleton(id: 10, joints: [child, root], maximumJoints: 2))
        XCTAssertNil(Skeleton(id: 10, joints: [root, root], maximumJoints: 2))
        for parent in [-1, 1, 2] {
            let invalid = Skeleton.Joint(id: 2, parentIndex: parent, restLocal: transform)
            XCTAssertNil(Skeleton(id: 10, joints: [root, invalid], maximumJoints: 2))
        }
        let first = try XCTUnwrap(Skeleton(id: 10, joints: valid, maximumJoints: 2))
        let second = try XCTUnwrap(Skeleton(id: 11, joints: valid, maximumJoints: 2))
        XCTAssertNil(first.pose(localTransforms: [transform]))
        XCTAssertNil(first.skinningMatrices(for: second.restPose))
    }

    func testSkinBindingRejectsInvalidInfluencesAndProducesCheckedPalette() throws {
        let transform = try XCTUnwrap(Skeleton.Transform())
        let root = Skeleton.Joint(id: 1, parentIndex: nil, restLocal: transform)
        let child = Skeleton.Joint(id: 2, parentIndex: 0, restLocal: transform)
        let skeleton = try XCTUnwrap(Skeleton(id: 1, joints: [root, child], maximumJoints: 2))
        let unrelated = try XCTUnwrap(Skeleton(id: 2, joints: [root, child], maximumJoints: 2))
        let positions: [SIMD3<Float>] = [[0, 0, 0], [1, 0, 0], [0, 1, 0]]
        let vertices = positions.map { SceneMesh.Vertex(position: $0, normal: [0, 0, 1]) }
        let mesh = try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0, 1, 2], linearColor: [1, 1, 1]))
        let row = try XCTUnwrap(SkinBinding.Influences(jointIndices: [0, 1, 0, 0],
                                                     weights: [0.25, 0.7495, 0, 0]))
        XCTAssertEqual(row.weights.x + row.weights.y, 1, accuracy: 0.00001)
        XCTAssertNil(SkinBinding.Influences(jointIndices: .zero, weights: [0.3, 0.2, 0, 0]))
        XCTAssertNil(SkinBinding.Influences(jointIndices: .zero, weights: [1, -0.1, 0.1, 0]))
        XCTAssertNil(SkinBinding.Influences(jointIndices: .zero, weights: [1, .nan, 0, 0]))
        let bad = try XCTUnwrap(SkinBinding.Influences(jointIndices: [0, 0, 0, 2], weights: [1, 0, 0, 0]))
        XCTAssertNil(SkinBinding(skeleton: skeleton, mesh: mesh, influences: [row]))
        XCTAssertNil(SkinBinding(skeleton: skeleton, mesh: mesh, influences: [row, row, bad]))
        let binding = try XCTUnwrap(SkinBinding(skeleton: skeleton, mesh: mesh, influences: [row, row, row]))
        XCTAssertEqual(binding.palette(for: skeleton.restPose)?.count, 2)
        XCTAssertNil(binding.palette(for: unrelated.restPose))
    }

    func testRejectsInvalidTransformsAndOverflowAlongParentChain() throws {
        XCTAssertNil(Skeleton.Transform(translation: [.infinity, 0, 0]))
        XCTAssertNil(Skeleton.Transform(rotationXYZW: [0, 0, 0, 2]))
        XCTAssertNil(Skeleton.Transform(rotationXYZW: [.nan, 0, 0, 1]))
        XCTAssertNil(Skeleton.Transform(scale: [0, 1, 1]))
        XCTAssertNil(Skeleton.Transform(scale: [-1, 1, 1]))
        let huge = try XCTUnwrap(Skeleton.Transform(translation: [.greatestFiniteMagnitude, 0, 0]))
        let transform = try XCTUnwrap(Skeleton.Transform())
        let skeleton = try XCTUnwrap(Skeleton(id: 4, joints: [
            .init(id: 1, parentIndex: nil, restLocal: transform),
            .init(id: 2, parentIndex: 0, restLocal: transform)
        ], maximumJoints: 2))
        let pose = try XCTUnwrap(skeleton.pose(localTransforms: [huge, huge]))
        XCTAssertNil(skeleton.globalMatrices(for: pose))
    }
}
