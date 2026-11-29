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
          