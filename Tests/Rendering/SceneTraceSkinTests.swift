import AegisAssets
import AegisCore
import AegisMetal
import Metal
import XCTest
import simd

final class SceneTraceSkinTests: XCTestCase {
    private let id = SceneRenderIdentifier(rawValue: 1)!

    func testNormalBasisAndCollapsedPoseRecovery() throws {
        let normal = simd_normalize(SIMD3<Float>(1,1,0))
        let tangent = SIMD4<Float>(simd_normalize(SIMD3<Float>(1,-1,0)), -1)
        let mesh = try XCTUnwrap(SceneMesh(vertices: [
            .init(position: .zero, normal: normal, uv: [0,0], tangent: tangent),
            .init(position: [1,-1,0], normal: normal, uv: [1,0], tangent: tangent),
            .init(position: [0,0,1], normal: normal, uv: [0,1], tangent: tangent)
        ], indices: [0,2,1], linearColor: [1,1,1]))
        let rig = try XCTUnwrap(Skeleton(id: 2, joints: [
            .init(id: 1, parentIndex: nil, restLocal: Skeleton.Transform()!)
        ], maximumJoints: 1))
        let row = SkinBinding.Influences(jointIndices: .zero, weights: [1,0,0,0])!
        let skin = try XCTUnwrap(SkinBinding(skeleton: rig, mesh: mesh, influences: [row,row,row]))
        func posed(_ scale: Float) throws -> SceneMesh {
            let pose = try XCTUnwrap(rig.pose(localTransforms: [Skeleton.Transform(scale: [scale,1,1])!]))
            return try SceneRenderMesh(identifier: id, skin: skin, pose: pose).mesh
        }
        XCTAssertThrowsError(try posed(1e-10)) {
            XCTAssertEqual($0 as? SceneSnapshotRendererError, .invalidPose)
        }
        let result = try posed(2)
        XCTAssertEqual(result.indices, mesh.indices)
        XCTAssertEqual(result.materials, mesh.materials)
        XCTAssertEqual(result.submeshes, mesh.submeshes)
        XCTAssertEqual(result.vertices.map(\.uv), mesh.vertices.map(\.uv))
        let v = result.vertices[1]
        XCTAssertEqual(v.position, [2,-1,0])
        XCTAssertLessThan(simd_distance(v.normal, simd_normalize([1,2,0])), 1e-5)
        let expected = SIMD4<Float>(simd_normalize(SIMD3<Float>(2,-1,0)), -1)
        XCTAssertLessThan(simd_distance(try XCTUnwrap(v.tangent), expected), 1e-5)
    }

    func testTraceRebuildsForAnimatedLimbAndRestoresOriginalSilhouette() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let rig = try SkinnedMeshPack.bundledLab()
        let rest = SceneRenderMesh(identifier: id, mesh: rig.binding.mesh)
        let bend = try SceneRenderMesh(identifier: id, skin: rig.binding, pose: XCTUnwrap(rig.clip.sample(at: 0)))
        let renderer = try SceneTraceRenderer(device: device, meshes: [rest], width: 64, height: 64)
        let origin = WorldPosition(meters: .zero)!
        let camera = SceneCameraPose(position: origin, orientation: .identity)
        let projection = ScenePerspectiveProjection(verticalFieldOfViewRadians: 1, aspectRatio: 1,
                                                    nearPlaneMeters: 0.1, farPlaneMeters: 10)!
        let light = SceneRenderDirectionalLight(directionTowardLight: [0,0,1], linearColor: [1,1,1], intensity: 1)!
        let view = SceneRenderView(identifier: id, previousCameraPose: camera, currentCameraPose: camera,
            projection: projection, worldOrigin: origin, maximumAxisOffsetMeters: 10, directionalLight: light)!
        let pose = SceneRenderPose(position: origin.offset(by: [0,0,-2.5])!, orientation: .identity)!
        let instance = SceneRenderInstance(identifier: id, entityIdentifier: id, meshIdentifier: id,
                                            previousPose: pose, currentPose: pose)
        let budget = SceneRenderSnapshotBudget(maximumViews: 1, maximumInstances: 1, maximumLogicalBytes: 65536)!
        func render(_ frame: UInt64, _ overrides: [SceneRenderMesh], history: Bool = false) throws -> SceneTraceRenderer.Result {
            let scene = try XCTUnwrap(RenderSceneSnapshot(frameIdentifier: frame, interpolationAlpha: 1,
                views: [view], instances: [instance], budget: budget))
            return try renderer.render(scene, viewID: id, cameraCutEpoch: 0, seed: 0,
                                       diffuse: false, reflections: false, deformedMeshes: overrides, skinnedHistory: history)
        }
        let initial = try render(1, [])
        let moved = try render(2, [bend])
        XCTAssertEqual(moved.history, .currentFrameOnly(.streamedSceneChanged))
        XCTAssertTrue(moved.pixels.allSatisfy { $0.w == 1 })
        let pairs = zip(initial.pixels, moved.pixels)
        XCTAssertGreaterThan(pairs.filter { $0.0.x > 0 && $0.1.x == 0 }.count, 50)
        XCTAssertGreaterThan(pairs.filter { $0.0.x == 0 && $0.1.x > 0 }.count, 50)
        XCTAssertEqual(try render(3, []).pixels, initial.pixels)
        XCTAssertThrowsError(try render(4, [bend,bend]))
        XCTAssertEqual(try render(4, [bend]).pixels, moved.pixels)

        let start = try render(5, [], history: true)
        let tracked = try render(6, [bend], history: true)
        XCTAssertEqual(start.history, .currentFrameOnly(.streamedSceneChanged))
        XCTAssertEqual(tracked.history, .framesCompatible)
        var retainedOnMovingLimb = 0
        for i in tracked.pixels.indices {
            if initial.pixels[i].x == 0 && moved.pixels[i].x > 0 && tracked.pixels[i].w == 2 {
                retainedOnMovingLimb += 1
            }
            if moved.pixels[i].x == 0 {
                XCTAssertEqual(tracked.pixels[i], [0,0,0,1])
            }
        }
        XCTAssertGreaterThan(retainedOnMovingLimb, 25)
        XCTAssertThrowsError(try render(7, [bend,bend], history: true))
        XCTAssertEqual(try render(7, [], history: true).pixels, initial.pixels)
        let base = rest.mesh
        let shifted = base.vertices.map {
            SceneMesh.Vertex(position: $0.position, normal: $0.normal, uv: [1,1], tangent: $0.tangent)
        }
        let remap = try XCTUnwrap(SceneMesh(vertices: shifted, indices: base.indices,
                                            materials: base.materials, submeshes: base.submeshes))
        let replacement = SceneRenderMesh(identifier: id, mesh: remap)
        XCTAssertThrowsError(try render(8, [replacement], history: true))
        XCTAssertEqual(try render(8, [replacement]).history, .currentFrameOnly(.initial))
    }
}
