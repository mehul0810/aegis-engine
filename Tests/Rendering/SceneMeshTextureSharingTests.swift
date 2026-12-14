import AegisCore
import AegisMetal
import Foundation
import Metal
import XCTest

final class SceneMeshTextureSharingTests: XCTestCase {
    func testAttachmentMismatchCannotBorrowCachedVariant() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let library = try device.makeLibrary(source: """
            #include <metal_stdlib>
            using namespace metal;
            vertex float4 v(uint i [[vertex_id]]) { return float4(0,0,0,1); }
            fragment float4 f() { return float4(1); }
            """, options: nil)
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "v")
        descriptor.fragmentFunction = library.makeFunction(name: "f")
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm_srgb
        var cache = SceneMeshPipelineCache(share: true)
        let original = try cache.pipeline(vertex: "v", fragment: "f", color: .bgra8Unorm_srgb) {
            try device.makeRenderPipelineState(descriptor: descriptor)
        }
        XCTAssertThrowsError(try cache.pipeline(vertex: "v", fragment: "f", color: .rgba16Float) {
            throw RenderError.resources
        })
        let retained = try cache.pipeline(vertex: "v", fragment: "f", color: .bgra8Unorm_srgb) {
            throw RenderError.resources
        }
        XCTAssertTrue(retained === original)
    }

    func testRendererSharesMatchingTexturesAndPipelinesWithPixelParity() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let vertices = [
            SceneMesh.Vertex(position: [-0.8, -0.5, 0], normal: [0, 0, 1], uv: [0, 0]),
            SceneMesh.Vertex(position: [0.8, -0.5, 0], normal: [0, 0, 1], uv: [1, 0]),
            SceneMesh.Vertex(position: [0, 1, 0], normal: [0, 0, 1], uv: [0.5, 1])
        ]
        let rgba: [UInt8] = [230, 70, 180, 255, 180, 80, 70, 255, 120, 60, 210, 255, 220, 90, 120, 255]
        let color = try XCTUnwrap(SceneMesh.BaseColor(width: 2, height: 2, rgba: rgba))
        let data = try XCTUnwrap(SceneMesh.LinearTexture(width: 2, height: 2, rgba: rgba))
        let factors = try XCTUnwrap(SceneMesh.MetallicRoughness(metallic: 0.3, roughness: 0.7))
        let mapped = try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0, 1, 2], linearColor: [1, 1, 1],
                                             baseColor: color, metallicRoughness: factors, metallicRoughnessMap: data))
        let unfiltered = try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0, 1, 2], linearColor: [1, 1, 1],
                                                 baseColor: color))
        let entries = [
            SceneMeshResourceTable.Entry(handle: .init(rawValue: 1), mesh: mapped),
            .init(handle: .init(rawValue: 2), mesh: mapped),
            .init(handle: .init(rawValue: 3), mesh: unfiltered)
        ]
        let regularTable = try XCTUnwrap(SceneMeshResourceTable(entries))
        let sharedTable = try XCTUnwrap(SceneMeshResourceTable(entries, shareIdenticalTextures: true, measureUploadTiming: true))
        XCTAssertEqual(sharedTable.estimatedLogicalBytes, regularTable.estimatedLogicalBytes)
        let layout = StreetLayout(footprint: Bounds([-8, 120], [8, 136]), buildings: [],
                                  playerStart: [0, 125], carStart: [0, 126], goal: [0, 130])
        let pipelineTable = try XCTUnwrap(SceneMeshResourceTable(entries, shareMaterialPipelines: true))
        let placements = try entries.enumerated().map { index, entry in
            let offset = Float(index - 1) * 2
            return try XCTUnwrap(BoxSceneSnapshot.MeshPlacement(translation: [offset, 1, 0], resource: entry.handle))
        }
        let view = try XCTUnwrap(BoxSceneSnapshot(eye: [0, 1.5, 7], target: [0, 1.5, 0],
                                                  boxes: [], meshPlacements: placements))
        let empty = try XCTUnwrap(BoxSceneSnapshot(eye: view.eye, target: view.target, boxes: [], meshPlacements: []))
        for hdr in [false, true] {
            let format = hdr ? ToneMapPass.sceneFormat : ToneMapPass.outputFormat
            let resolve = hdr ? try ToneMapPass(device: device) : nil
            let regular = try StreetRenderer(device: device, color: format, layout: layout, meshTable: regularTable)
            let shared = try StreetRenderer(device: device, color: format, layout: layout, meshTable: sharedTable)
            let pipelineShared = try StreetRenderer(device: device, color: format, layout: layout, meshTable: pipelineTable)
            XCTAssertEqual(regular.meshPipelines.requests, 3)
            XCTAssertEqual(regular.meshPipelines.creations, 3)
            XCTAssertEqual(pipelineShared.meshPipelines.requests, 3)
            XCTAssertEqual(pipelineShared.meshPipelines.creations, 2)
            XCTAssertEqual(pipelineShared.meshTextureUploads, regular.meshTextureUploads)
            XCTAssertNil(regular.meshUploadTiming)
            let timing = try XCTUnwrap(shared.meshUploadTiming)
            XCTAssertGreaterThan(timing.geometryBuffersMS, 0)
            XCTAssertGreaterThan(timing.texturesMS, 0)
            XCTAssertGreaterThan(timing.materialPipelinesMS, 0)
            XCTAssertEqual(regular.meshTextureUploads.requests, 7)
            XCTAssertEqual(regular.meshTextureUploads.uploads, 7)
            XCTAssertEqual(regular.meshTextureUploads.logicalUploadedBytes, 104)
            XCTAssertEqual(shared.meshTextureUploads.requests, 7)
            XCTAssertEqual(shared.meshTextureUploads.uploads, 4)
            XCTAssertEqual(shared.meshTextureUploads.logicalUploadedBytes, 60)

            let plan = try XCTUnwrap(OffscreenFramePlan(width: 256, height: 256, maximumBufferBytes: device.maxBufferLength,
                                                        budgetBytes: 2 * 1024 * 1024, hdr: hdr))
            let targets = try StreetOffscreenBindings.allocate(plan: plan, device: device)
            func render(_ renderer: StreetRenderer, _ scene: BoxSceneSnapshot) throws -> Data {
                let command = try XCTUnwrap(renderer.queue.makeCommandBuffer())
                XCTAssertTrue(renderer.encode(snapshot: scene, aspect: 1, pass: targets.makeScenePass(), command: command))
                if let resolve {
                    let source = try XCTUnwrap(targets.radiance)
                    XCTAssertTrue(resolve.encode(source: source, output: targets.output, command: command))
                }
                try targets.encodeReadback(command)
                command.commit()
                command.waitUntilCompleted()
                XCTAssertEqual(command.status, .completed)
                return Data(bytes: targets.readback.contents(), count: plan.readbackBytes)
            }
            let original = try render(regular, view)
            XCTAssertNotEqual(original, try render(regular, empty))
            XCTAssertEqual(try render(shared, view), original)
            XCTAssertEqual(try render(pipelineShared, view), original)
        }
    }
}
