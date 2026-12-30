import AegisCore
import AegisMetal
import Metal
import XCTest

final class SkinFiberTests: XCTestCase {
    func testThreeFilteredLanesBlendOverOpaqueBackingAndRespectDepth() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let rig = try XCTUnwrap(Skeleton(id: 31, joints: [
            .init(id: 1, parentIndex: nil, restLocal: try XCTUnwrap(Skeleton.Transform()))
        ], maximumJoints: 1))
        let weight = try XCTUnwrap(SkinBinding.Influences(jointIndices: .zero, weights: [1,0,0,0]))
        let handle = SceneMeshResourceTable.Handle(rawValue: 1)
        let red = SceneMesh.MaterialHandle(rawValue: 1), blue = SceneMesh.MaterialHandle(rawValue: 2)
        let factors = try XCTUnwrap(SceneMesh.MetallicRoughness(metallic: 0, roughness: 1))
        let map = try XCTUnwrap(SceneMesh.LinearTexture(width: 1, height: 1, rgba: [255,255,0,255]))
        let hair = try XCTUnwrap(SceneMesh.Material(handle: red, linearColor: [1,0,0],
                                                    metallicRoughness: factors, metallicRoughnessMap: map))
        let backing = try XCTUnwrap(SceneMesh.Material(handle: blue, linearColor: [0,0,1],
                                                       metallicRoughness: factors, metallicRoughnessMap: map))
        let plan = try XCTUnwrap(OffscreenFramePlan(width: 128, height: 128, maximumBufferBytes: device.maxBufferLength,
                                                    budgetBytes: 1024*1024, hdr: false))
        let target = try StreetOffscreenBindings.allocate(plan: plan, device: device)
        let placement = try XCTUnwrap(BoxSceneSnapshot.MeshPlacement(translation: .zero, resource: handle))
        let scene = try XCTUnwrap(BoxSceneSnapshot(eye: [0,0,2], target: .zero, boxes: [], meshPlacements: [placement]))
        func draw(_ z: Float, coverage: Bool, repeatStrip: Bool = false) throws -> [SIMD4<UInt8>] {
            let uv: [SIMD2<Float>] = [[0,0],[1,0],[1,1],[0,1]]
            let vertices = [Float(0), z].flatMap { depth in
                uv.map { SceneMesh.Vertex(position: [2*$0.x-1,2*$0.y-1,depth], normal: [0,0,1], uv: $0) }
            }
            // Fiber submesh intentionally comes first in the asset.
            let strip: [UInt16] = [0,1,2,0,2,3]
            let fibers = repeatStrip ? strip + strip : strip
            let indices = fibers + [4,5,6,4,6,7]
            let mesh = try XCTUnwrap(SceneMesh(vertices: vertices, indices: indices,
                materials: [hair,backing], submeshes: [
                    try XCTUnwrap(.init(indexRange: fibers.indices, material: red)),
                    try XCTUnwrap(.init(indexRange: fibers.count..<indices.count, material: blue))]))
            let table = try XCTUnwrap(SceneMeshResourceTable([.init(handle: handle, mesh: mesh)], shareMaterialPipelines: true))
            let binding = try XCTUnwrap(SkinBinding(skeleton: rig, mesh: mesh, influences: Array(repeating: weight, count: 8)))
            var skin = StreetMeshSkin(handle: handle, binding: binding, framesInFlight: 1, budgetBytes: 4096)
            if coverage {
                skin.fiberMaterial = red
                XCTAssertThrowsError(try StreetRenderer(device: device, color: target.output.pixelFormat, meshTable: table, skin: skin))
            }
            skin.usesSurfaceGradients = true
            let renderer = try StreetRenderer(device: device, color: target.output.pixelFormat, meshTable: table, skin: skin)
            let command = try XCTUnwrap(renderer.queue.makeCommandBuffer())
            XCTAssertEqual(try renderer.encodeSkinned(snapshot: scene, pose: rig.restPose, slot: 0,
                aspect: 1, pass: target.makeScenePass(), command: command), .sceneEncoded)
            try target.encodeReadback(command)
            command.commit()
            command.waitUntilCompleted()
            XCTAssertEqual(command.status, .completed)
            let row = target.readback.contents().advanced(by: 64*plan.readbackStride).assumingMemoryBound(to: SIMD4<UInt8>.self)
            return (16..<112).map { row[$0] }
        }
        let covered = try draw(-0.1, coverage: true)
        let opaque = try draw(-0.1, coverage: false)
        let hidden = try draw(0.1, coverage: true)
        let doubled = try draw(-0.1, coverage: true, repeatStrip: true)
        // With a strict less-than depth test a depth-writing proxy would
        // cull the second copy instead of blending both over the backing.
        XCTAssertGreaterThan(doubled[48].z, covered[48].z)
        XCTAssertLessThan(doubled[48].x, covered[48].x)
        XCTAssertEqual(hidden, try draw(0.1, coverage: false))
        let lit = covered.indices.map { Int(covered[$0].z) > Int(hidden[$0].z)+15 }
        XCTAssertEqual(lit.indices.filter { lit[$0] && ($0 == 0 || !lit[$0-1]) }.count, 3)
        for i in lit.indices where lit[i] {
            XCTAssertGreaterThan(covered[i].x, opaque[i].x)
            XCTAssertLessThan(covered[i].z, opaque[i].z)
            XCTAssertEqual(covered[i].w, 255)
        }
    }
}
