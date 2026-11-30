import AegisCore
import simd
import XCTest

final class SkeletonTests: XCTestCase {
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
