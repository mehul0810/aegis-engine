import AegisCore
import AegisMetal
import XCTest

final class CharacterMeshBatchTests: XCTestCase {
    func testIndependentActorMeshesUseExistingDeformationAndAggregateBudget() throws {
        let skeleton = try XCTUnwrap(Skeleton(id: 7, joints: [
            .init(id: 1, parentIndex: nil, restLocal: XCTUnwrap(Skeleton.Transform()))
        ], maximumJoints: 1))
        let mesh = try XCTUnwrap(SceneMesh(vertices: [
            .init(position: [0,0,0], normal: [0,0,1]),
            .init(position: [1,0,0], normal: [0,0,1]),
            .init(position: [0,1,0], normal: [0,0,1])
        ], indices: [0,1,2], linearColor: [0.5,0.5,0.5]))
        let row = try XCTUnwrap(SkinBinding.Influences(jointIndices: .zero, weights: [1,0,0,0]))
        let skin = try XCTUnwrap(SkinBinding(skeleton: skeleton, mesh: mesh,
            influences: Array(repeating: row, count: 3)))
        let transform = try XCTUnwrap(Skeleton.Transform(translation: [2,0,0]))
        let clip = try XCTUnwrap(SkeletalClip(skeleton: skeleton, durationSeconds: 1, tracks: [
            .init(jointIndex: 0, keyframes: [.init(timeSeconds: 0, transform: skeleton.restPose.locals[0]),
                                            .init(timeSeconds: 1, transform: transform)])
        ], maximumKeyframes: 2))
        var batch = try CharacterAnimationRoster(rigs: [.init(id: 9, skin: skin, clips: [clip])],
                                                maximumActors: 2, maximumActiveJoints: 2, maximumSourceKeyframes: 2)
        let a = CharacterAnimationRoster.Actor(id: 1, generation: 1), b = CharacterAnimationRoster.Actor(id: 2, generation: 1)
        try batch.spawn(a, rigID: 9, meshIdentifier: XCTUnwrap(.init(rawValue: 11)))
        try batch.spawn(b, rigID: 9, meshIdentifier: XCTUnwrap(.init(rawValue: 12)))
        let result = try batch.advance(expectedTick: 0, seconds: 0.1, updates: [
            .init(actor: a), .init(actor: b, motion: .travel(distanceMetres: 0.5, metresPerCycle: 1))
        ])
        XCTAssertThrowsError(try CharacterMeshBatch.bake(result, maximumVertices: 5, maximumLogicalBytes: 1 << 20))
        XCTAssertThrowsError(try CharacterMeshBatch.bake(result, maximumVertices: 6,
                                                         maximumLogicalBytes: mesh.logicalByteCount * 2 - 1))
        let deformed = try CharacterMeshBatch.bake(result, maximumVertices: 6,
                                                   maximumLogicalBytes: mesh.logicalByteCount * 2)
        XCTAssertEqual(deformed.map(\.identifier.rawValue), [11,12])
        XCTAssertEqual(deformed[0].mesh.vertices[0].position.x, 0.2, accuracy: 1e-5)
        XCTAssertEqual(deformed[1].mesh.vertices[0].position.x, 1, accuracy: 1e-5)
        XCTAssertEqual(deformed[0].mesh.vertices[0].normal, [0,0,1])
        XCTAssertEqual(deformed[1].mesh.vertices[0].normal, [0,0,1])
    }
}
