import AegisCore
import AegisMetal
import Foundation
import Metal
import XCTest

final class StreetSkinnedMeshTests: XCTestCase {
    private func mesh(rotated: Bool = false) throws -> SceneMesh {
        let positions: [SIMD3<Float>] = [[-0.9, -0.35, 0], [0.9, -0.35, 0], [0.9, 0.35, 0], [-0.9, 0.35, 0]]
        let uv: [SIMD2<Float>] = [[0, 0], [1, 0], [1, 1], [0, 1]]
        let tangent: SIMD4<Float> = rotated ? [0, 1, 0, 1] : [1, 0, 0, 1]
        let vertices = zip(positions, uv).map { position, uv in
            let point: SIMD3<Float> = rotated ? [-position.y, position.x, position.z] : position
            return SceneMesh.Vertex(position: point, normal: [0, 0, 1], uv: uv, tangent: tangent)
        }
        let factors = try XCTUnwrap(SceneMesh.MetallicRoughness(metallic: 0.12, roughness: 0.65))
        let normal = try XCTUnwrap(SceneMesh.LinearTexture(width: 1, height: 1, rgba: [190, 130, 200, 255]))
        return try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0, 1, 2, 0, 2, 3],
                                       linearColor: [0.8, 0.22, 0.06], metallicRoughness: factors, normalMap: normal))
    }

    func testLitSkinnedDrawKeepsStaticAndBindControlsAcrossQueuedFrames() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let rest = try XCTUnwrap(Skeleton.Transform())
        let skeleton = try XCTUnwrap(Skeleton(id: 1, joints: [.init(id: 1, parentIndex: nil, restLocal: rest)], maximumJoints: 1))
        let turn = try XCTUnwrap(Skeleton.Transform(rotationXYZW: [0, 0, sin(Float.pi / 4), cos(Float.pi / 4)]))
        let pose = try XCTUnwrap(skeleton.pose(localTransforms: [turn]))
        let asset = try mesh()
        let row = try XCTUnwrap(SkinBinding.Influences(jointIndices: .zero, weights: [1, 0, 0, 0]))
        let binding = try XCTUnwrap(SkinBinding(skeleton: skeleton, mesh: asset,
                                               influences: Array(repeating: row, count: asset.vertices.count)))
        let handle = SceneMeshResourceTable.Handle(rawValue: 13)
        let config = StreetMeshSkin(handle: handle, binding: binding, framesInFlight: 2, budgetBytes: 4096)
        let table = try XCTUnwrap(SceneMeshResourceTable([.init(handle: handle, mesh: asset)]))
        let oracleTable = try XCTUnwrap(SceneMeshResourceTable([.init(handle: handle, mesh: try mesh(rotated: true))]))
        let layout = StreetLayout(footprint: Bounds([-8, 120], [8, 136]), buildings: [],
                                  playerStart: [0, 125], carStart: [0, 126], goal: [0, 130])
        let color = ToneMapPass.outputFormat
        let reference = try StreetRenderer(device: device, color: color, layout: layout, meshTable: table)
        let skinned = try StreetRenderer(device: device, color: color, layout: layout, meshTable: table, skin: config)
        let oracle = try StreetRenderer(device: device, color: color, layout: layout, meshTable: oracleTable)
        XCTAssertThrowsError(try StreetRenderer(device: device, color: color, layout: layout, meshTable: oracleTable, skin: config))
        let placement = try XCTUnwrap(BoxSceneSnapshot.MeshPlacement(translation: [0, 1.2, 0], resource: handle))
        let scene = try XCTUnwrap(BoxSceneSnapshot(eye: [0, 1.2, 4], target: [0, 1.2, 0],
                                                   boxes: [], meshPlacements: [placement]))
        let empty = try XCTUnwrap(BoxSceneSnapshot(eye: scene.eye, target: scene.target, boxes: [], meshPlacements: []))
        let plan = try XCTUnwrap(OffscreenFramePlan(width: 256, height: 256, maximumBufferBytes: device.maxBufferLength,
                                                    budgetBytes: 2 * 1024 * 1024))

        func encode(_ renderer: StreetRenderer, pose: Skeleton.Pose? = nil, slot: Int = 0)
            throws -> (any MTLCommandBuffer, StreetOffscreenBindings) {
            let frame = try StreetOffscreenBindings.allocate(plan: plan, device: device)
            let command = try XCTUnwrap(renderer.queue.makeCommandBuffer())
            let pass = frame.makeScenePass()
            if let pose {
                XCTAssertEqual(try renderer.encodeSkinned(snapshot: scene, pose: pose, slot: slot, aspect: 1,
                                                         pass: pass, command: command), .sceneEncoded)
            } else {
                XCTAssertTrue(renderer.encode(snapshot: scene, aspect: 1, pass: pass, command: command))
            }
            try frame.encodeReadback(command)
            return (command, frame)
        }

        func pixels(_ work: (any MTLCommandBuffer, StreetOffscreenBindings)) -> Data {
            work.0.waitUntilCompleted()
            XCTAssertEqual(work.0.status, .completed)
            return Data(bytes: work.1.readback.contents(), count: plan.readbackBytes)
        }

        let old = try encode(reference)
        let disabled = try encode(skinned)
        let neutral = try encode(skinned, pose: skeleton.restPose, slot: 0)
        let animated = try encode(skinned, pose: pose, slot: 1)
        let expected = try encode(oracle)

        let noPlacement = try XCTUnwrap(skinned.queue.makeCommandBuffer())
        XCTAssertThrowsError(try skinned.encodeSkinned(snapshot: empty, pose: pose, slot: 0, aspect: 1,
                                                        pass: neutral.1.makeScenePass(), command: noPlacement))
        for work in [old, disabled, neutral, animated, expected] { work.0.commit() }
        let staticPixels = pixels(old)
        XCTAssertEqual(pixels(disabled), staticPixels)
        XCTAssertEqual(pixels(neutral), staticPixels)
        let posed = pixels(animated)
        XCTAssertNotEqual(posed, staticPixels)
        XCTAssertEqual(posed, pixels(expected))
    }
}
