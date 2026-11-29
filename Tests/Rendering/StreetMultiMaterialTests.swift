import AegisCore
import AegisAssets
import AegisMetal
@testable import AegisPlatform
import Foundation
import Metal
import XCTest

final class StreetMultiMaterialTests: XCTestCase {
    func testNativeHostDrawsSharedMaterialHandlesAcrossSubmeshes() async throws {
        try await MainActor.run {
            guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
            let mesh = try Self.decodeTwoMaterialPack()
            let hosted = try Application(layout: .testStreet, title: "Test", presentation: nil,
                                         decoration: mesh, pointLight: nil).makeRenderer(device: device)
            let direct = try StreetRenderer(device: device, color: .bgra8Unorm_srgb,
                                            layout: .testStreet, decoration: mesh)
            let scene = StreetSimulation(layout: .testStreet).snapshot
            let hostedPixels = try Self.render(hosted, device: device, scene: scene)
            XCTAssertEqual(hostedPixels, try Self.render(direct, device: device, scene: scene))

            let counts = Self.colorCounts(hostedPixels)
            XCTAssertGreaterThan(counts.red, 100, "The first material submesh should produce red pixels")
            XCTAssertGreaterThan(counts.blue, 100, "The second material submesh should produce blue pixels")
        }
    }

    func testLegacyMaterialsKeepTheirPipelineBesideInstancedOverrides() async throws {
        try await MainActor.run {
            guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
            let red = try XCTUnwrap(SceneMesh.Material(handle: .init(rawValue: 2), linearColor: [1, 0.04, 0.04]))
            let blue = try XCTUnwrap(SceneMesh.Material(handle: .init(rawValue: 9), linearColor: [0.04, 0.04, 1]))
            let mesh = try XCTUnwrap(SceneMesh(
                vertices: Self.vertices(), indices: [0, 1, 2, 0, 2, 3, 4, 5, 6, 4, 6, 7], materials: [red, blue],
                submeshes: [
                    try XCTUnwrap(SceneMesh.Submesh(indexRange: 0..<6, material: red.handle)),
                    try XCTUnwrap(SceneMesh.Submesh(indexRange: 6..<12, material: blue.handle)),
                ]))
            let road = try XCTUnwrap(SceneMesh.MetallicRoughness(metallic: 0.1, roughness: 0.8))
            let overrides = StreetInstancedMaterials(road: road)
            let hosted = try Application(layout: .testStreet, title: "Test", presentation: nil,
                                         decoration: mesh, pointLight: nil, instancedMaterials: overrides)
                .makeRenderer(device: device)
            let direct = try StreetRenderer(device: device, color: .bgra8Unorm_srgb, layout: .testStreet,
                                            decoration: mesh, instancedMaterials: overrides)
            let scene = StreetSimulation(layout: .testStreet).snapshot
            let pixels = try Self.render(hosted, device: device, scene: scene)
            XCTAssertEqual(pixels, try Self.render(direct, device: device, scene: scene))
            let counts = Self.colorCounts(pixels)
            XCTAssertGreaterThan(counts.red, 100)
            XCTAssertGreaterThan(counts.blue, 100)
        }
    }

    private static func colorCounts(_ pixels: Data) -> (red: Int, blue: Int) {
        var redPixels = 0, bluePixels = 0
        for index in stride(from: 0, to: pixels.count, by: 4) {
            let blue = Int(pixels[index]), green = Int(pixels[index + 1]), red = Int(pixels[index + 2])
            if red > green + 12, red > blue + 12 { redPixels += 1 }
            if blue > green + 12, blue > red + 12 { bluePixels += 1 }
        }
        return (redPixels, bluePixels)
    }

    private static func decodeTwoMaterialPack() throws -> SceneMesh {
        let rows = vertices().map { vertex in
            [vertex.position.x, vertex.position.y, vertex.position.z,
             vertex.normal.x, vertex.normal.y, vertex.normal.z, vertex.uv.x, vertex.uv.y].map(Double.init)
        }
        let fixture: [String: Any] = [
            "version": 5, "vertices": rows, "indices": [0, 1, 2, 0, 2, 3, 4, 5, 6, 4, 6, 7],
            "materials": [
                ["id": 2, "linearColor": [1, 0.04, 0.04],
                 "metallicRoughness": ["metallic": 0.0, "roughness": 0.8]],
                ["id": 9, "linearColor": [0.04, 0.04, 1],
                 "metallicRoughness": ["metallic": 0.0, "roughness": 0.8]],
            ],
            "submeshes": [
                ["indexStart": 0, "indexCount": 6, "material": 2],
                ["indexStart": 6, "indexCount": 6, "material": 9],
            ],
        ]
        return try StaticMeshPack.decode(JSONSerialization.data(withJSONObject: fixture))
    }

    private static func vertices() -> [SceneMesh.Vertex] {
        [
            SceneMesh.Vertex(position: [-4, -1, 9], normal: [0, 0, 1]),
            SceneMesh.Vertex(position: [0, -1, 9], normal: [0, 0, 1]),
            SceneMesh.Vertex(position: [0, 6, 9], normal: [0, 0, 1]),
            SceneMesh.Vertex(position: [-4, 6, 9], normal: [0, 0, 1]),
            SceneMesh.Vertex(position: [0, -1, 9], normal: [0, 0, 1]),
            SceneMesh.Vertex(position: [4, -1, 9], normal: [0, 0, 1]),
            SceneMesh.Vertex(position: [4, 6, 9], normal: [0, 0, 1]),
            SceneMesh.Vertex(position: [0, 6, 9], normal: [0, 0, 1]),
        ]
    }

    private static func render(_ renderer: StreetRenderer, device: any MTLDevice, scene: SceneSnapshot) throws -> Data {
        let size = 256, rowBytes = size * 4
        let colorDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb,
                                                                        width: size, height: size, mipmapped: false)
        colorDescriptor.usage = .renderTarget; colorDescriptor.storageMode = .private
        let depthDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: StreetRenderer.depthFormat,
                                                                        width: size, height: size, mipmapped: false)
        depthDescriptor.usage = .renderTarget; depthDescriptor.storageMode = .private
        let color = try XCTUnwrap(device.makeTexture(descriptor: colorDescriptor))
        let depth = try XCTUnwrap(device.makeTexture(descriptor: depthDescriptor))
        let readback = try XCTUnwrap(device.makeBuffer(length: rowBytes * size, options: .storageModeShared))
        let command = try XCTUnwrap(renderer.queue.makeCommandBuffer())
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = color
        pass.colorAttachments[0].loadAction = .clear; pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = StreetRenderer.sky
        pass.depthAttachment.texture = depth
        pass.depthAttachment.loadAction = .clear; pass.depthAttachment.storeAction = .dontCare
        pass.depthAttachment.clearDepth = 1
        XCTAssertTrue(renderer.encode(scene: scene, aspect: 1, pass: pass, command: command))
        let blit = try XCTUnwrap(command.makeBlitCommandEncoder())
        blit.copy(from: color, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(x: 0, y: 0, z: 0),
                  sourceSize: .init(width: size, height: size, depth: 1), to: readback,
                  destinationOffset: 0, destinationBytesPerRow: rowBytes, destinationBytesPerImage: rowBytes * size)
        blit.endEncoding(); command.commit(); command.waitUntilCompleted()
        XCTAssertEqual(command.status, .completed)
        return Data(bytes: readback.contents(), count: rowBytes * size)
    }
}
