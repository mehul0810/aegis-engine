import AegisCore
import AegisMetal
import Metal
import simd
import XCTest

final class SkinDiffuseProfileTests: XCTestCase {
    // Independent area quadrature in Cartesian coordinates, truncated
    // to five standard deviations in each tangent direction.
    private func expectedChange(cosine: Double, sigma: Double, vh: Double) -> Double {
        var sum = 0.0
        for i in 0..<128 {
            let x = (Double(i) + 0.5) / 12.8 - 5
            for j in 0..<128 {
                let y = (Double(j) + 0.5) / 12.8 - 5
                let r = sqrt(x*x + y*y)
                let incidence = cosine * cos(r*sigma) + sqrt(1 - cosine*cosine) * x/r * sin(r*sigma)
                sum += max(0, incidence) * exp(-0.5*r*r)
            }
        }
        let integrated = sum / (12.8 * 12.8 * 2 * Double.pi)
        let fresnel = 0.04 + 0.96 * pow(1-vh, 5)
        return 3 * (1 - fresnel) / .pi * (integrated - max(0, cosine))
    }

    func testLocalDiffusionOnOneMaterialMatchesHalfFloatReadback() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let rig = try XCTUnwrap(Skeleton(id: 12, joints: [
            .init(id: 1, parentIndex: nil, restLocal: try XCTUnwrap(Skeleton.Transform()))
        ], maximumJoints: 1))
        let row = try XCTUnwrap(SkinBinding.Influences(jointIndices: .zero, weights: [1,0,0,0]))
        let handle = SceneMeshResourceTable.Handle(rawValue: 1)
        let lengths = SIMD3<Double>(0.0036, 0.0016, 0.0009)
        let factors = try XCTUnwrap(SceneMesh.MetallicRoughness(metallic: 0, roughness: 1))
        let data = try XCTUnwrap(SceneMesh.LinearTexture(width: 1, height: 1, rgba: [255,255,0,255]))
        let materials = try [UInt16(1), 2].map { id in
            try XCTUnwrap(SceneMesh.Material(handle: .init(rawValue: id), linearColor: [1,1,1],
                                              metallicRoughness: factors, metallicRoughnessMap: data))
        }
        let parts = try [0, 1].map { i in
            try XCTUnwrap(SceneMesh.Submesh(indexRange: (i*3)..<(i*3+3), material: materials[i].handle))
        }
        let profile = try XCTUnwrap(SkinDiffuseProfile(material: materials[0].handle, radius: 0.08, lengths: lengths))
        let plan = try XCTUnwrap(OffscreenFramePlan(width: 65, height: 65, maximumBufferBytes: device.maxBufferLength,
                                                    budgetBytes: 1024*1024, hdr: true))
        let target = try StreetOffscreenBindings.allocate(plan: plan, device: device)
        let texture = try XCTUnwrap(target.radiance)
        XCTAssertEqual(texture.pixelFormat, .rgba16Float)
        let pixel = try XCTUnwrap(device.makeBuffer(length: 256, options: .storageModeShared))
        let sun = simd_normalize(SIMD3<Double>(-0.64,0.74,0.33))
        let perpendicular = simd_normalize(SIMD3<Double>(sun.z,0,-sun.x))
        let vh = simd_normalize(sun + [0,0,1]).z
        for cosine in [-0.013, 0.0, 0.013] {
            let n = SIMD3<Float>(sun * cosine + perpendicular * sqrt(1 - cosine*cosine))
            let triangle: [SIMD3<Float>] = [[-0.8,-0.8,0],[0.8,-0.8,0],[0,0.8,0]]
            let vertices = (triangle + triangle.map { $0 + [2,0,0] }).map {
                SceneMesh.Vertex(position: $0, normal: n, uv: [0.5,0.5])
            }
            let mesh = try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0,1,2,3,4,5],
                                                materials: materials, submeshes: parts))
            let table = try XCTUnwrap(SceneMeshResourceTable([.init(handle: handle, mesh: mesh)], shareMaterialPipelines: true))
            let binding = try XCTUnwrap(SkinBinding(skeleton: rig, mesh: mesh, influences: Array(repeating: row, count: 6)))
            var skin = StreetMeshSkin(handle: handle, binding: binding, framesInFlight: 1, budgetBytes: 4096)
            skin.diffusion = profile
            XCTAssertThrowsError(try StreetRenderer(device: device, color: texture.pixelFormat, meshTable: table, skin: skin))
            skin.usesSurfaceGradients = true
            let renderer = try StreetRenderer(device: device, color: texture.pixelFormat, meshTable: table, skin: skin)
            func read(_ offset: Float, animated: Bool) throws -> SIMD3<Double> {
                let placement = try XCTUnwrap(BoxSceneSnapshot.MeshPlacement(translation: [offset,0,0], resource: handle))
                let scene = try XCTUnwrap(BoxSceneSnapshot(eye: [0,0,4], target: .zero, boxes: [], meshPlacements: [placement]))
                let cmd = try XCTUnwrap(renderer.queue.makeCommandBuffer())
                if animated {
                    XCTAssertEqual(try renderer.encodeSkinned(snapshot: scene, pose: rig.restPose, slot: 0, aspect: 1,
                        pass: target.makeScenePass(), command: cmd), .sceneEncoded)
                } else {
                    XCTAssertTrue(renderer.encode(snapshot: scene, aspect: 1, pass: target.makeScenePass(), command: cmd))
                }
                let blit = try XCTUnwrap(cmd.makeBlitCommandEncoder())
                blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(x: 32, y: 32, z: 0),
                          sourceSize: .init(width: 1, height: 1, depth: 1), to: pixel, destinationOffset: 0,
                          destinationBytesPerRow: 256, destinationBytesPerImage: 256)
                blit.endEncoding()
                cmd.commit()
                cmd.waitUntilCompleted()
                XCTAssertEqual(cmd.status, .completed)
                let rgba = pixel.contents().load(as: SIMD4<Float16>.self)
                return [Double(rgba.x), Double(rgba.y), Double(rgba.z)]
            }
            let baseline = try read(0, animated: false)
            let change = try read(0, animated: true) - baseline
            XCTAssertEqual(try read(-2, animated: true), baseline)
            for c in 0..<3 {
                let expected = expectedChange(cosine: cosine, sigma: lengths[c]/0.08, vh: vh)
                XCTAssertEqual(change[c], expected, accuracy: 0.0005)
            }
        }
    }
}
