import AegisCore
import XCTest

final class SceneMeshMaterialTests: XCTestCase {
    func testSubmeshesCanReuseBoundedMaterialHandles() throws {
        let red = try material(id: 7, color: [1, 0.1, 0.1])
        let blue = try material(id: 11, color: [0.1, 0.1, 1])
        let submeshes = [
            try XCTUnwrap(SceneMesh.Submesh(indexRange: 0..<3, material: red.handle)),
            try XCTUnwrap(SceneMesh.Submesh(indexRange: 3..<6, material: blue.handle)),
            try XCTUnwrap(SceneMesh.Submesh(indexRange: 6..<9, material: red.handle)),
        ]
        let mesh = try XCTUnwrap(SceneMesh(vertices: vertices(), indices: (0..<9).map(UInt16.init),
                                           materials: [red, blue], submeshes: submeshes))

        XCTAssertEqual(mesh.materials.count, 2)
        XCTAssertEqual(mesh.submeshes.map(\.material), [red.handle, blue.handle, red.handle])
        XCTAssertEqual(mesh.materials[0].linearColor, [1, 0.1, 0.1])
    }

    func testRejectsInvalidMaterialTablesAndSubmeshPartitions() throws {
        let red = try material(id: 7, color: [1, 0, 0])
        let blue = try material(id: 11, color: [0, 0, 1])
        let green = try material(id: 13, color: [0, 1, 0])
        let good = [
            try XCTUnwrap(SceneMesh.Submesh(indexRange: 0..<3, material: red.handle)),
            try XCTUnwrap(SceneMesh.Submesh(indexRange: 3..<6, material: blue.handle)),
            try XCTUnwrap(SceneMesh.Submesh(indexRange: 6..<9, material: red.handle)),
        ]
        let indices = (0..<9).map(UInt16.init)
        XCTAssertNotNil(SceneMesh(vertices: vertices(), indices: indices, materials: [red, blue], submeshes: good))
        XCTAssertNil(SceneMesh(vertices: vertices(), indices: indices, materials: [red, blue],
                               submeshes: [good[0],
                                           try XCTUnwrap(SceneMesh.Submesh(indexRange: 6..<9, material: blue.handle))]))
        XCTAssertNil(SceneMesh(vertices: vertices(), indices: indices, materials: [red, blue],
                               submeshes: [try XCTUnwrap(SceneMesh.Submesh(indexRange: 0..<6, material: red.handle)),
                                           try XCTUnwrap(SceneMesh.Submesh(indexRange: 3..<9, material: blue.handle))]))
        XCTAssertNil(SceneMesh(vertices: vertices(), indices: indices, materials: [red, green], submeshes: good))
        XCTAssertNil(SceneMesh(vertices: vertices(), indices: indices, materials: [red, red], submeshes: good))
        XCTAssertNil(SceneMesh.Submesh(indexRange: 1..<4, material: red.handle))
        XCTAssertNil(SceneMesh.Submesh(indexRange: 0..<0, material: red.handle))
    }

    func testAnyNormalMappedSubmeshRequiresValidatedTangents() throws {
        let normal = try XCTUnwrap(SceneMesh.LinearTexture(width: 1, height: 1, rgba: [128, 128, 255, 255]))
        let factors = try XCTUnwrap(SceneMesh.MetallicRoughness(metallic: 0, roughness: 0.7))
        let mapped = try XCTUnwrap(SceneMesh.Material(handle: .init(rawValue: 7), linearColor: [1, 1, 1],
                                                      metallicRoughness: factors, normalMap: normal))
        let plain = try material(id: 11, color: [0.5, 0.5, 0.5])
        let submeshes = [try XCTUnwrap(SceneMesh.Submesh(indexRange: 0..<3, material: mapped.handle)),
                         try XCTUnwrap(SceneMesh.Submesh(indexRange: 3..<6, material: plain.handle))]
        let indices = (0..<6).map(UInt16.init)
        XCTAssertNil(SceneMesh(vertices: vertices(), indices: indices, materials: [mapped, plain], submeshes: submeshes))
        let withTangents = vertices().map { SceneMesh.Vertex(position: $0.position, normal: $0.normal,
                                                             uv: $0.uv, tangent: [1, 0, 0, 1]) }
        XCTAssertNotNil(SceneMesh(vertices: withTangents, indices: indices, materials: [mapped, plain], submeshes: submeshes))
    }

    func testNormalScaleAcceptsFiniteStrengthsAndRejectsInvalidMaterialValues() throws {
        let normal = try XCTUnwrap(SceneMesh.LinearTexture(width: 1, height: 1, rgba: [220, 128, 180, 255]))
        let factors = try XCTUnwrap(SceneMesh.MetallicRoughness(metallic: 0, roughness: 0.7))
        XCTAssertEqual(SceneMesh.Material(handle: .init(rawValue: 7), linearColor: [1, 1, 1],
                                          metallicRoughness: factors, normalMap: normal,
                                          normalScale: -4)?.normalScale, -4)
        XCTAssertEqual(SceneMesh.Material(handle: .init(rawValue: 8), linearColor: [1, 1, 1],
                                          metallicRoughness: factors, normalMap: normal,
                                          normalScale: .greatestFiniteMagnitude)?.normalScale,
                       .greatestFiniteMagnitude)
        for value: Float in [.nan, .infinity, -.infinity] {
            XCTAssertNil(SceneMesh.Material(handle: .init(rawValue: 9), linearColor: [1, 1, 1],
                                            metallicRoughness: factors, normalMap: normal,
                                            normalScale: value))
        }
        XCTAssertNil(SceneMesh.Material(handle: .init(rawValue: 10), linearColor: [1, 1, 1],
                                        normalScale: 2),
                      "A scale without a normal map is an invalid material value.")
    }

    func testEmissiveFactorIsFiniteAndBoundedLinearRadiance() throws {
        let material = try XCTUnwrap(SceneMesh.Material(
            handle: .init(rawValue: 12), linearColor: [1, 1, 1], emissiveFactor: [0.1, 0.4, 1]
        ))
        XCTAssertEqual(material.emissiveFactor, [0.1, 0.4, 1])
        XCTAssertEqual(material.emissiveFactor, try XCTUnwrap(SceneMesh(
            vertices: vertices().prefix(3).map { $0 }, indices: [0, 1, 2], linearColor: [1, 1, 1],
            emissiveFactor: [0.1, 0.4, 1]
        )).emissiveFactor)

        for value: SIMD3<Float> in [[-0.01, 0, 0], [0, 1.01, 0], [.nan, 0, 0],
                                    [0, .infinity, 0], [0, 0, -.infinity]] {
            XCTAssertNil(SceneMesh.Material(handle: .init(rawValue: 13), linearColor: [1, 1, 1],
                                            emissiveFactor: value))
        }
    }

    func testLegacyInitializerReferencesKeepTheirOriginalFunctionTypes() throws {
        typealias MaterialFactory = (SceneMesh.MaterialHandle, SIMD3<Float>, SceneMesh.BaseColor?,
                                     SceneMesh.MetallicRoughness?, SceneMesh.LinearTexture?,
                                     SceneMesh.LinearTexture?, Float) -> SceneMesh.Material?
        let materialFactory: MaterialFactory = SceneMesh.Material.init(
            handle:linearColor:baseColor:metallicRoughness:metallicRoughnessMap:normalMap:normalScale:
        )
        let legacyMaterial = try XCTUnwrap(materialFactory(.init(rawValue: 14), [1, 1, 1], nil, nil, nil, nil, 1))
        XCTAssertEqual(legacyMaterial.emissiveFactor, .zero)

        typealias MeshFactory = ([SceneMesh.Vertex], [UInt16], SIMD3<Float>, SceneMesh.BaseColor?,
                                 SceneMesh.MetallicRoughness?, SceneMesh.LinearTexture?,
                                 SceneMesh.LinearTexture?, Float) -> SceneMesh?
        let meshFactory: MeshFactory = SceneMesh.init(
            vertices:indices:linearColor:baseColor:metallicRoughness:metallicRoughnessMap:normalMap:normalScale:
        )
        let legacyMesh = try XCTUnwrap(meshFactory(vertices().prefix(3).map { $0 }, [0, 1, 2], [1, 1, 1],
                                                  nil, nil, nil, nil, 1))
        XCTAssertEqual(legacyMesh.emissiveFactor, .zero)
    }

    func testLogicalByteCountIncludesElementStridesAndDecodedTexturePixels() throws {
        let baseColor = try XCTUnwrap(SceneMesh.BaseColor(
            width: 2, height: 1, rgba: Array(repeating: 255, count: 8)
        ))
        let metallicRoughness = try XCTUnwrap(SceneMesh.LinearTexture(
            width: 1, height: 1, rgba: [0, 128, 255, 255]
        ))
        let factors = try XCTUnwrap(SceneMesh.MetallicRoughness(metallic: 0.5, roughness: 0.5))
        let material = try XCTUnwrap(SceneMesh.Material(
            handle: .init(rawValue: 7), linearColor: [1, 1, 1], baseColor: baseColor,
            metallicRoughness: factors, metallicRoughnessMap: metallicRoughness
        ))
        let submesh = try XCTUnwrap(SceneMesh.Submesh(indexRange: 0..<3, material: material.handle))
        let mesh = try XCTUnwrap(SceneMesh(
            vertices: vertices().prefix(3).map { $0 }, indices: [0, 1, 2],
            materials: [material], submeshes: [submesh]
        ))
        let expectedElementBytes = 3 * MemoryLayout<SceneMesh.Vertex>.stride
            + 3 * MemoryLayout<UInt16>.stride
            + MemoryLayout<SceneMesh.Material>.stride
            + MemoryLayout<SceneMesh.Submesh>.stride

        XCTAssertEqual(mesh.logicalByteCount, expectedElementBytes + 8 + 4)
    }

    private func material(id: UInt16, color: SIMD3<Float>) throws -> SceneMesh.Material {
        let factors = try XCTUnwrap(SceneMesh.MetallicRoughness(metallic: 0, roughness: 0.8))
        return try XCTUnwrap(SceneMesh.Material(handle: .init(rawValue: id), linearColor: color,
                                                metallicRoughness: factors))
    }

    private func vertices() -> [SceneMesh.Vertex] {
        [
            SceneMesh.Vertex(position: [-3, 0, 9], normal: [0, 0, 1]),
            SceneMesh.Vertex(position: [-1, 0, 9], normal: [0, 0, 1]),
            SceneMesh.Vertex(position: [-2, 2, 9], normal: [0, 0, 1]),
            SceneMesh.Vertex(position: [-1, 0, 9], normal: [0, 0, 1]),
            SceneMesh.Vertex(position: [1, 0, 9], normal: [0, 0, 1]),
            SceneMesh.Vertex(position: [0, 2, 9], normal: [0, 0, 1]),
            SceneMesh.Vertex(position: [1, 0, 9], normal: [0, 0, 1]),
            SceneMesh.Vertex(position: [3, 0, 9], normal: [0, 0, 1]),
            SceneMesh.Vertex(position: [2, 2, 9], normal: [0, 0, 1]),
        ]
    }
}
