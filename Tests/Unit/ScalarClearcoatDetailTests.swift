import AegisCore
import XCTest

final class ScalarClearcoatDetailTests: XCTestCase {
    func testBareControlKeepsImplicitPBRSubstrateAndUncoatedCompatibility() throws {
        let handle = SceneMesh.MaterialHandle(rawValue: 1)
        let coated = try XCTUnwrap(SceneMesh.Material(handle: handle, linearColor: [0.2, 0.4, 0.6],
            clearcoatFactor: 0.8, clearcoatRoughnessFactor: 0.15))
        XCTAssertNil(coated.metallicRoughness)
        let bare = try XCTUnwrap(ScalarClearcoatDetail.substrateOnly.material(from: coated))
        XCTAssertEqual(bare.clearcoatFactor, 0)
        XCTAssertEqual(bare.metallicRoughness, coated.resolvedMetallicRoughness)
        XCTAssertEqual(bare.variantV1, coated.variantV1)
        XCTAssertEqual(bare.linearColor, coated.linearColor)
        XCTAssertEqual(ScalarClearcoatDetail.authored.material(from: coated), coated)
        let plain = try XCTUnwrap(SceneMesh.Material(handle: handle, linearColor: [0.2, 0.4, 0.6]))
        XCTAssertEqual(ScalarClearcoatDetail.substrateOnly.material(from: plain), plain)
        XCTAssertEqual(plain.variantV1, .legacy)
    }

    func testMappedMaterialAndGeometryArePreservedAndSelectionIsAtomic() throws {
        let body = SceneMesh.MaterialHandle(rawValue: 8)
        let trim = SceneMesh.MaterialHandle(rawValue: 9)
        let base = try XCTUnwrap(SceneMesh.BaseColor(width: 1, height: 1, rgba: [90, 40, 20, 255]))
        let map = try XCTUnwrap(SceneMesh.LinearTexture(width: 1, height: 1, rgba: [0, 150, 220, 255]))
        let normal = try XCTUnwrap(SceneMesh.LinearTexture(width: 1, height: 1, rgba: [128, 128, 255, 255]))
        let factors = try XCTUnwrap(SceneMesh.MetallicRoughness(metallic: 0.7, roughness: 0.4))
        let paint = try XCTUnwrap(SceneMesh.Material(handle: body, linearColor: [0.3, 0.2, 0.1],
            baseColor: base, metallicRoughness: factors, metallicRoughnessMap: map, normalMap: normal,
            normalScale: 0.75, emissiveFactor: [0.01, 0, 0], clearcoatFactor: 0.8, clearcoatRoughnessFactor: 0.1))
        let accent = try XCTUnwrap(SceneMesh.Material(handle: trim, linearColor: [0.05, 0.05, 0.05]))
        let points: [SIMD3<Float>] = [[0,0,0], [1,0,0], [0,1,0], [1,1,0]]
        let vertices = points.map { SceneMesh.Vertex(position: $0, normal: [0,0,1], uv: [$0.x, $0.y],
                                                        tangent: [1,0,0,1]) }
        let mesh = try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0,1,2, 2,1,3],
            materials: [paint, accent], submeshes: [
                try XCTUnwrap(SceneMesh.Submesh(indexRange: 0..<3, material: body)),
                try XCTUnwrap(SceneMesh.Submesh(indexRange: 3..<6, material: trim))
            ]))
        let approximation = try XCTUnwrap(ScalarClearcoatDetail(coatWeight: 0.5, minimumCoatRoughness: 0.3))
        let variant = try XCTUnwrap(ScalarClearcoatDetail.mesh(from: mesh,
            selections: [.init(material: body, detail: approximation)]))
        XCTAssertEqual(variant.vertices, mesh.vertices)
        XCTAssertEqual(variant.indices, mesh.indices)
        XCTAssertEqual(variant.submeshes, mesh.submeshes)
        XCTAssertEqual(variant.materials[1], accent)
        let changed = variant.materials[0]
        XCTAssertEqual(changed.clearcoatFactor, 0.4)
        XCTAssertEqual(changed.clearcoatRoughnessFactor, 0.3)
        XCTAssertEqual(changed.baseColor, base)
        XCTAssertEqual(changed.metallicRoughnessMap, map)
        XCTAssertEqual(changed.normalMap, normal)
        XCTAssertEqual(changed.normalScale, paint.normalScale)
        XCTAssertEqual(changed.emissiveFactor, paint.emissiveFactor)
        XCTAssertEqual(changed.variantV1, paint.variantV1)
        XCTAssertEqual(variant.logicalByteCount, mesh.logicalByteCount)
        XCTAssertNil(ScalarClearcoatDetail.mesh(from: mesh,
            selections: [.init(material: body, detail: approximation), .init(material: body, detail: .substrateOnly)]))
        XCTAssertNil(ScalarClearcoatDetail.mesh(from: mesh,
            selections: [.init(material: .init(rawValue: 10), detail: approximation)]))
        XCTAssertNil(ScalarClearcoatDetail(coatWeight: .nan))
        XCTAssertNil(ScalarClearcoatDetail(coatWeight: 1, minimumCoatRoughness: 2))
    }
}
