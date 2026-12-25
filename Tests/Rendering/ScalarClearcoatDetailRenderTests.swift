import AegisCore
@testable import AegisMetal
@testable import AegisPlatform
import Foundation
import Metal
import simd
import XCTest

final class ScalarClearcoatDetailRenderTests: XCTestCase {
    func testSubstrateControlAndPartialDetailUseExistingScalarPath() async throws {
        try await MainActor.run {
            guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
            let scene = StreetSimulation(layout: .testStreet).snapshot
            var camera = try XCTUnwrap(StreetCameraSession(layout: .testStreet, occluders: .empty, options: nil))
            let eye = try XCTUnwrap(camera.resolve(scene: scene, aspect: 1, elapsed: nil).eye)
            let point = SIMD3<Float>(0, 2.5, 9)
            let view = simd_normalize(eye - point)
            let sun = simd_normalize(SIMD3<Float>(-0.64, 0.74, 0.33))
            let normal = simd_normalize(view + sun)
            let color = SIMD3<Float>(0.28, 0.065, 0.018)
            let handle = SceneMesh.MaterialHandle(rawValue: 12)
            let points: [SIMD3<Float>] = [[-4,-1,9], [4,-1,9], [4,6,9], [-4,6,9]]
            let vertices = points.map { SceneMesh.Vertex(position: $0, normal: normal) }
            func mesh(_ material: SceneMesh.Material) throws -> SceneMesh {
                try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0,1,2, 0,2,3], materials: [material],
                    submeshes: [try XCTUnwrap(SceneMesh.Submesh(indexRange: 0..<6, material: handle))]))
            }
            let original = try mesh(XCTUnwrap(SceneMesh.Material(handle: handle, linearColor: color,
                clearcoatFactor: 1, clearcoatRoughnessFactor: 0.48)))
            let derivedBare = try XCTUnwrap(ScalarClearcoatDetail.mesh(from: original,
                selections: [.init(material: handle, detail: .substrateOnly)]))
            let explicitBare = try mesh(XCTUnwrap(SceneMesh.Material(handle: handle, linearColor: color,
                metallicRoughness: SceneMesh.MetallicRoughness(metallic: 0, roughness: 1))))
            let detail = try XCTUnwrap(ScalarClearcoatDetail(coatWeight: 0.5))
            let derivedHalf = try XCTUnwrap(ScalarClearcoatDetail.mesh(from: original,
                selections: [.init(material: handle, detail: detail)]))
            let explicitHalf = try mesh(XCTUnwrap(SceneMesh.Material(handle: handle, linearColor: color,
                metallicRoughness: SceneMesh.MetallicRoughness(metallic: 0, roughness: 1),
                clearcoatFactor: 0.5, clearcoatRoughnessFactor: 0.48)))
            @MainActor func read(_ mesh: SceneMesh) throws -> Data {
                let renderer = try StreetRenderer(device: device, color: ToneMapPass.sceneFormat,
                    layout: .testStreet, decoration: mesh, pointLight: nil)
                return try readStreetPixels(renderer, device: device, scene: scene, linearHDR: true)
            }
            let bare = try read(derivedBare)
            let full = try read(original)
            let half = try read(derivedHalf)
            XCTAssertEqual(bare, try read(explicitBare))
            XCTAssertEqual(half, try read(explicitHalf))
            XCTAssertNotEqual(bare, full)
            let a = bare.withUnsafeBytes { $0.bindMemory(to: Float16.self).map { Float($0) } }
            let b = half.withUnsafeBytes { $0.bindMemory(to: Float16.self).map { Float($0) } }
            let c = full.withUnsafeBytes { $0.bindMemory(to: Float16.self).map { Float($0) } }
            var maximumError: Float = 0, maximumSignal: Float = 0
            for i in a.indices where i % 4 != 3 {
                XCTAssertTrue(a[i].isFinite && b[i].isFinite && c[i].isFinite)
                let expected = (a[i] + c[i]) * 0.5
                maximumError = max(maximumError, abs(b[i] - expected) / max(1, abs(expected)))
                maximumSignal = max(maximumSignal, abs(c[i] - a[i]))
            }
            XCTAssertGreaterThan(maximumSignal, 0.01)
            XCTAssertLessThan(maximumError, 0.002)
        }
    }
}
