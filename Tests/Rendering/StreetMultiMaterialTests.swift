import AegisCore
import AegisAssets
@testable import AegisMetal
@testable import AegisPlatform
import Foundation
import Metal
import simd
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
            let hostedPixels = try readStreetPixels(hosted, device: device, scene: scene)
            XCTAssertEqual(hostedPixels, try readStreetPixels(direct, device: device, scene: scene))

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
            let pixels = try readStreetPixels(hosted, device: device, scene: scene)
            XCTAssertEqual(pixels, try readStreetPixels(direct, device: device, scene: scene))
            let counts = Self.colorCounts(pixels)
            XCTAssertGreaterThan(counts.red, 100)
            XCTAssertGreaterThan(counts.blue, 100)
        }
    }

    func testEmissiveMaterialUsesTheSameRadianceInHostedAndDirectStreetRenderers() async throws {
        try await MainActor.run {
            guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
            let factors = try XCTUnwrap(SceneMesh.MetallicRoughness(metallic: 0, roughness: 0.8))
            let material = try XCTUnwrap(SceneMesh.Material(
                handle: .init(rawValue: 5), linearColor: [0.01, 0.01, 0.01],
                metallicRoughness: factors, emissiveFactor: [0, 0.5, 0]
            ))
            let mesh = try XCTUnwrap(SceneMesh(
                vertices: Self.vertices(), indices: [0, 1, 2, 0, 2, 3, 4, 5, 6, 4, 6, 7],
                materials: [material],
                submeshes: [try XCTUnwrap(SceneMesh.Submesh(indexRange: 0..<12, material: material.handle))]
            ))
            let hosted = try Application(layout: .testStreet, title: "Test", presentation: nil,
                                         decoration: mesh, pointLight: nil).makeRenderer(device: device)
            let direct = try StreetRenderer(device: device, color: .bgra8Unorm_srgb,
                                            layout: .testStreet, decoration: mesh)
            let scene = StreetSimulation(layout: .testStreet).snapshot
            let hostedPixels = try readStreetPixels(hosted, device: device, scene: scene)
            let directPixels = try readStreetPixels(direct, device: device, scene: scene)
            XCTAssertEqual(hostedPixels, directPixels)
            XCTAssertGreaterThan(Self.colorCounts(hostedPixels).green, 100,
                                  "The imported emissive factor should contribute visible green radiance.")
        }
    }

    func testEmissionOnlyMaterialUsesNeutralPBRDefaultsWithDiffuseProbe() async throws {
        try await MainActor.run {
            guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
            let material = try XCTUnwrap(SceneMesh.Material(
                handle: .init(rawValue: 6), linearColor: [0.01, 0.01, 0.01], emissiveFactor: [0, 0.5, 0]
            ))
            let mesh = try XCTUnwrap(SceneMesh(
                vertices: Self.vertices(), indices: [0, 1, 2, 0, 2, 3, 4, 5, 6, 4, 6, 7],
                materials: [material],
                submeshes: [try XCTUnwrap(SceneMesh.Submesh(indexRange: 0..<12, material: material.handle))]
            ))
            XCTAssertFalse(mesh.hasMetallicRoughness)
            XCTAssertTrue(mesh.hasPBRShading)
            let probe = try XCTUnwrap(StreetDiffuseEnvironmentProbe(
                width: 8, height: 4, linearRGB: [SIMD3<Float>](repeating: [0.3, 0.3, 0.3], count: 32)
            ))
            let hosted = try Application(layout: .testStreet, title: "Test", presentation: nil,
                                         decoration: mesh, pointLight: nil, diffuseProbe: probe)
                .makeRenderer(device: device)
            let direct = try StreetRenderer(device: device, color: .bgra8Unorm_srgb,
                                            layout: .testStreet, decoration: mesh, diffuseProbe: probe)
            let scene = StreetSimulation(layout: .testStreet).snapshot
            let hostedPixels = try readStreetPixels(hosted, device: device, scene: scene)
            let directPixels = try readStreetPixels(direct, device: device, scene: scene)
            XCTAssertEqual(hostedPixels, directPixels)
            XCTAssertGreaterThan(Self.colorCounts(hostedPixels).green, 100,
                                  "Emission-only materials should render through the diffuse-probe PBR path.")
        }
    }

    func testClearcoatLayerChangesRenderedPixelsAndMatchesHostedRenderer() async throws {
        try await MainActor.run {
            guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
            let factors = try XCTUnwrap(SceneMesh.MetallicRoughness(metallic: 0.62, roughness: 0.46))
            let scene = StreetSimulation(layout: .testStreet).snapshot
            var cameraSession = try XCTUnwrap(StreetCameraSession(
                layout: .testStreet, occluders: .empty, options: nil
            ))
            let camera = cameraSession.resolve(scene: scene, aspect: 1, elapsed: nil)
            let eye = try XCTUnwrap(camera.eye)
            let point = SIMD3<Float>(0, 2.5, 9)
            let view = simd_normalize(eye - point)
            let sun = simd_normalize(SIMD3<Float>(-0.64, 0.74, 0.33))
            let coatNormal = simd_normalize(view + sun)
            XCTAssertGreaterThan(simd_dot(coatNormal, view), 0.5)
            XCTAssertGreaterThan(simd_dot(coatNormal, sun), 0.5)
            func mesh(clearcoat: Float, normal: SIMD3<Float> = [0, 0, 1]) throws -> SceneMesh {
                let material = try XCTUnwrap(SceneMesh.Material(
                    handle: .init(rawValue: 12), linearColor: [0.28, 0.065, 0.018],
                    metallicRoughness: factors, clearcoatFactor: clearcoat,
                    // Keep the 8-bit visibility fixture from collapsing into a saturated peak.
                    clearcoatRoughnessFactor: 0.48
                ))
                let vertices = Self.vertices().map {
                    SceneMesh.Vertex(position: $0.position, normal: normal, uv: $0.uv)
                }
                return try XCTUnwrap(SceneMesh(
                    vertices: vertices, indices: [0, 1, 2, 0, 2, 3, 4, 5, 6, 4, 6, 7],
                    materials: [material],
                    submeshes: [try XCTUnwrap(SceneMesh.Submesh(indexRange: 0..<12, material: material.handle))]
                ))
            }
            @MainActor func render(_ mesh: SceneMesh) throws -> (hosted: Data, direct: Data) {
                let hostedRenderer = try Application(layout: .testStreet, title: "Test", presentation: nil,
                                                     decoration: mesh, pointLight: nil).makeRenderer(device: device)
                let directRenderer = try StreetRenderer(device: device, color: .bgra8Unorm_srgb,
                                                        layout: .testStreet, decoration: mesh)
                return (try readStreetPixels(hostedRenderer, device: device, scene: scene),
                        try readStreetPixels(directRenderer, device: device, scene: scene))
            }
            let base = try render(mesh(clearcoat: 0, normal: coatNormal))
            let partial = try render(mesh(clearcoat: 0.5, normal: coatNormal))
            let coated = try render(mesh(clearcoat: 1, normal: coatNormal))
            XCTAssertEqual(base.hosted, base.direct)
            XCTAssertEqual(partial.hosted, partial.direct)
            XCTAssertEqual(coated.hosted, coated.direct)
            XCTAssertNotEqual(base.hosted, partial.hosted,
                              "A partial clearcoat factor must affect visible material shading.")
            var changedPixels = 0
            var largestDelta = 0
            for offset in stride(from: 0, to: base.hosted.count, by: 4) {
                let delta = (0..<3).map {
                    abs(Int(base.hosted[offset + $0]) - Int(coated.hosted[offset + $0]))
                }.max() ?? 0
                if delta > 2 { changedPixels += 1 }
                largestDelta = max(largestDelta, delta)
            }
            XCTAssertGreaterThan(changedPixels, 25, "A nonzero clearcoat layer must affect visible material shading.")
            XCTAssertGreaterThan(largestDelta, 8)

            // Test the layer equation before the SDR attachment clips highlights.
            func radiance(_ factor: Float) throws -> [Float] {
                let surface = try mesh(clearcoat: factor, normal: coatNormal)
                let renderer = try StreetRenderer(device: device, color: ToneMapPass.sceneFormat,
                                                  layout: .testStreet, decoration: surface, pointLight: nil)
                let data = try readStreetPixels(renderer, device: device, scene: scene, linearHDR: true)
                return data.withUnsafeBytes { bytes in
                    bytes.bindMemory(to: Float16.self).map { Float($0) }
                }
            }
            let bare = try radiance(0)
            let half = try radiance(0.5)
            let full = try radiance(1)
            var maximumError: Float = 0
            var maximumSignal: Float = 0
            for index in bare.indices where index % 4 != 3 {
                guard bare[index].isFinite, half[index].isFinite, full[index].isFinite else {
                    return XCTFail("Nonfinite clearcoat radiance at component \(index)")
                }
                let expected = (bare[index] + full[index]) * 0.5
                let error = abs(half[index] - expected) / max(1, abs(expected))
                maximumError = max(maximumError, error)
                maximumSignal = max(maximumSignal, abs(full[index] - bare[index]))
            }
            XCTAssertGreaterThan(maximumSignal, 0.01)
            XCTAssertLessThan(maximumError, 0.002, "Half coat must interpolate linear HDR radiance.")
        }
    }

    func testClearcoatUsesMeshNormalWhenBaseNormalMapIsPresent() async throws {
        try await MainActor.run {
            guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
            let factors = try XCTUnwrap(SceneMesh.MetallicRoughness(metallic: 1, roughness: 0.48))
            let scene = StreetSimulation(layout: .testStreet).snapshot
            var cameraSession = try XCTUnwrap(StreetCameraSession(
                layout: .testStreet, occluders: .empty, options: nil
            ))
            let camera = cameraSession.resolve(scene: scene, aspect: 1, elapsed: nil)
            let eye = try XCTUnwrap(camera.eye)
            let coatPoint = SIMD3<Float>(0, 2.5, 9)
            let view = simd_normalize(eye - coatPoint)
            let sun = simd_normalize(SIMD3<Float>(-0.64, 0.74, 0.33))
            let coatNormal = simd_normalize(view + sun)
            let axis = abs(coatNormal.y) < 0.9 ? SIMD3<Float>(0, 1, 0) : SIMD3<Float>(1, 0, 0)
            let tangent = simd_normalize(simd_cross(axis, coatNormal))
            let vertices = Self.vertices().map {
                SceneMesh.Vertex(position: $0.position, normal: coatNormal, uv: $0.uv,
                                 tangent: SIMD4(tangent, 1))
            }
            func mesh(normalRGBA: [UInt8], clearcoat: Float) throws -> SceneMesh {
                let normal = try XCTUnwrap(SceneMesh.LinearTexture(width: 1, height: 1, rgba: normalRGBA))
                let material = try XCTUnwrap(SceneMesh.Material(
                    handle: .init(rawValue: 13), linearColor: [0, 0, 0], metallicRoughness: factors,
                    normalMap: normal, clearcoatFactor: clearcoat, clearcoatRoughnessFactor: 0.12
                ))
                return try XCTUnwrap(SceneMesh(
                    vertices: vertices, indices: [0, 1, 2, 0, 2, 3, 4, 5, 6, 4, 6, 7],
                    materials: [material],
                    submeshes: [try XCTUnwrap(SceneMesh.Submesh(indexRange: 0..<12, material: material.handle))]
                ))
            }
            let probe = try XCTUnwrap(StreetDiffuseEnvironmentProbe(
                width: 8, height: 4, linearRGB: Array(repeating: SIMD3<Float>(repeating: 0.2), count: 32)
            ))
            func render(_ mesh: SceneMesh, diffuseProbe: StreetDiffuseEnvironmentProbe?) throws -> Data {
                let renderer = try StreetRenderer(device: device, color: .bgra8Unorm_srgb,
                                                  layout: .testStreet, decoration: mesh,
                                                  diffuseProbe: diffuseProbe)
                return try readStreetPixels(renderer, device: device, scene: scene)
            }
            for optionalProbe in [Optional<StreetDiffuseEnvironmentProbe>.none, probe] {
                let flatBase = try render(mesh(normalRGBA: [128, 128, 255, 255], clearcoat: 0),
                                          diffuseProbe: optionalProbe)
                let flatCoated = try render(mesh(normalRGBA: [128, 128, 255, 255], clearcoat: 1),
                                            diffuseProbe: optionalProbe)
                let tiltedBase = try render(mesh(normalRGBA: [255, 128, 128, 255], clearcoat: 0),
                                            diffuseProbe: optionalProbe)
                let tiltedCoated = try render(mesh(normalRGBA: [255, 128, 128, 255], clearcoat: 1),
                                              diffuseProbe: optionalProbe)
                func linear(_ byte: UInt8) -> Float {
                    let value = Float(byte) / 255
                    return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
                }
                var maximumCoatDifference: Float = 0
                var maximumCoatSignal: Float = 0
                for offset in stride(from: 0, to: flatBase.count, by: 4) {
                    for channel in 0..<3 {
                        let flatDelta = linear(flatCoated[offset + channel]) - linear(flatBase[offset + channel])
                        let tiltedDelta = linear(tiltedCoated[offset + channel]) - linear(tiltedBase[offset + channel])
                        maximumCoatDifference = max(maximumCoatDifference, abs(flatDelta - tiltedDelta))
                        maximumCoatSignal = max(maximumCoatSignal, max(abs(flatDelta), abs(tiltedDelta)))
                    }
                }
                XCTAssertGreaterThan(maximumCoatSignal, 0.01, "The fixture must expose the coat lobe.")
                XCTAssertLessThan(maximumCoatDifference, 0.01,
                                  "A base normal map must not tilt the untextured clearcoat layer.")
            }
        }
    }

    func testClearcoatStillAttenuatesLitBaseWhenCoatNormalFacesAwayFromLight() async throws {
        try await MainActor.run {
            guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
            let scene = StreetSimulation(layout: .testStreet).snapshot
            var cameraSession = try XCTUnwrap(StreetCameraSession(
                layout: .testStreet, occluders: .empty, options: nil
            ))
            let camera = cameraSession.resolve(scene: scene, aspect: 1, elapsed: nil)
            let eye = try XCTUnwrap(camera.eye)
            let point = SIMD3<Float>(0, 2.5, 9)
            let view = simd_normalize(eye - point)
            let sun = simd_normalize(SIMD3<Float>(-0.64, 0.74, 0.33))
            let halfVector = simd_normalize(sun + view)
            let lightSide = sun - halfVector * simd_dot(sun, halfVector)
            let lightSideLength = simd_length(lightSide)
            XCTAssertGreaterThan(lightSideLength, 0.01, "The fixture needs distinct view and light directions.")
            let normalizedLightSide = lightSide / lightSideLength
            let normalSideComponent: Float = sqrt(1 - 0.02 * 0.02)
            let coatVector = halfVector * 0.02 - normalizedLightSide * normalSideComponent
            let coatNormal = simd_normalize(coatVector)
            XCTAssertLessThan(simd_dot(coatNormal, sun), -0.01)
            XCTAssertGreaterThan(simd_dot(coatNormal, view), 0.01)

            let axis = abs(coatNormal.y) < 0.9 ? SIMD3<Float>(0, 1, 0) : SIMD3<Float>(1, 0, 0)
            let tangent = simd_normalize(simd_cross(axis, coatNormal))
            let bitangent = simd_cross(coatNormal, tangent)
            let baseNormal = halfVector
            let localNormal = SIMD3(simd_dot(baseNormal, tangent), simd_dot(baseNormal, bitangent),
                                    simd_dot(baseNormal, coatNormal))
            XCTAssertGreaterThan(localNormal.z, 0)
            func encodeNormalComponent(_ value: Float) -> UInt8 {
                UInt8(max(0, min(255, Int(((value * 0.5 + 0.5) * 255).rounded()))))
            }
            let normalMap = try XCTUnwrap(SceneMesh.LinearTexture(
                width: 1, height: 1,
                rgba: [encodeNormalComponent(localNormal.x), encodeNormalComponent(localNormal.y),
                       encodeNormalComponent(localNormal.z), 255]
            ))
            let factors = try XCTUnwrap(SceneMesh.MetallicRoughness(metallic: 1, roughness: 0.24))
            let vertices = Self.vertices().map {
                SceneMesh.Vertex(position: $0.position, normal: coatNormal, uv: $0.uv,
                                 tangent: SIMD4(tangent, 1))
            }
            func mesh(clearcoat: Float) throws -> SceneMesh {
                let material = try XCTUnwrap(SceneMesh.Material(
                    handle: .init(rawValue: 14), linearColor: [0.75, 0.12, 0.035],
                    metallicRoughness: factors, normalMap: normalMap,
                    clearcoatFactor: clearcoat, clearcoatRoughnessFactor: 0.14
                ))
                return try XCTUnwrap(SceneMesh(
                    vertices: vertices, indices: [0, 1, 2, 0, 2, 3, 4, 5, 6, 4, 6, 7],
                    materials: [material],
                    submeshes: [try XCTUnwrap(SceneMesh.Submesh(indexRange: 0..<12, material: material.handle))]
                ))
            }
            func render(_ mesh: SceneMesh) throws -> Data {
                let renderer = try StreetRenderer(device: device, color: .bgra8Unorm_srgb,
                                                  layout: .testStreet, decoration: mesh, pointLight: nil)
                return try readStreetPixels(renderer, device: device, scene: scene)
            }
            let base = try render(mesh(clearcoat: 0))
            let coated = try render(mesh(clearcoat: 1))
            func linear(_ byte: UInt8) -> Float {
                let value = Float(byte) / 255
                return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
            }
            var darkenedPixels = 0
            var maximumDarkening: Float = 0
            for offset in stride(from: 0, to: base.count, by: 4) {
                let delta = linear(base[offset + 2]) - linear(coated[offset + 2])
                if delta > 0.01 { darkenedPixels += 1 }
                maximumDarkening = max(maximumDarkening, delta)
            }
            XCTAssertGreaterThan(darkenedPixels, 25,
                                 "The back-facing coat should still attenuate the lit base layer.")
            XCTAssertGreaterThan(maximumDarkening, 0.02)
        }
    }

    private static func colorCounts(_ pixels: Data) -> (red: Int, green: Int, blue: Int) {
        var redPixels = 0, greenPixels = 0, bluePixels = 0
        for index in stride(from: 0, to: pixels.count, by: 4) {
            let blue = Int(pixels[index]), green = Int(pixels[index + 1]), red = Int(pixels[index + 2])
            if red > green + 12, red > blue + 12 { redPixels += 1 }
            if green > blue + 12, green > red + 12 { greenPixels += 1 }
            if blue > green + 12, blue > red + 12 { bluePixels += 1 }
        }
        return (redPixels, greenPixels, bluePixels)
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
}
