import AegisCore
@testable import AegisMetal
import Metal
import XCTest

final class SkinSurfaceRegionTests: XCTestCase {
    private func characterMesh(mapped: Bool = false) throws -> SceneMesh {
        let texture = try XCTUnwrap(SceneMesh.BaseColor(width: 1, height: 1, rgba: [220,190,180,255]))
        let normal = try XCTUnwrap(SceneMesh.LinearTexture(width: 1, height: 1, rgba: [128,128,255,255]))
        let factors = try XCTUnwrap(SceneMesh.MetallicRoughness(metallic: 0, roughness: 0.5))
        let materials = try (1...3).map { id in
            try XCTUnwrap(SceneMesh.Material(handle: .init(rawValue: UInt16(id)), linearColor: [1,1,1],
                baseColor: texture, metallicRoughness: factors, normalMap: mapped ? normal : nil))
        }
        var vertices: [SceneMesh.Vertex] = []
        var submeshes: [SceneMesh.Submesh] = []
        for index in 0..<3 {
            let x = Float(index) - 1.5
            let positions: [SIMD3<Float>] = [[x,-0.5,0],[x+0.8,-0.5,0],[x+0.4,0.5,0]]
            for position in positions {
                vertices.append(.init(position: position, normal: [0,0,1],
                                      tangent: mapped ? [1,0,0,1] : nil))
            }
            submeshes.append(try XCTUnwrap(.init(indexRange: (3*index)..<(3*index+3),
                                                 material: materials[index].handle)))
        }
        return try XCTUnwrap(SceneMesh(vertices: vertices, indices: (0..<9).map { UInt16($0) },
                                        materials: materials, submeshes: submeshes))
    }

    private func region(_ id: UInt16, radius: Double = 0.08) throws -> SkinSurfaceRegion {
        try XCTUnwrap(.init(material: .init(rawValue: id), curvatureRadiusMetres: radius,
                           diffusionLengthsMetres: [0.0036,0.0016,0.0009]))
    }

    func testPublicRegionsValidateAndChargeExistingMaterialTables() throws {
        let mesh = try characterMesh()
        let id = try XCTUnwrap(SceneRenderIdentifier(rawValue: 9))
        let standard = SceneRenderMesh(identifier: id, mesh: mesh)
        let face = try region(1), hands = try region(2, radius: 0.04)
        XCTAssertNil(SkinSurfaceRegion(material: face.material, curvatureRadiusMetres: 0,
                                       diffusionLengthsMetres: [0.0036,0.0016,0.0009]))
        let selected = try SceneRenderMesh(identifier: id, mesh: mesh, skinRegions: [hands,face])
        XCTAssertEqual(selected.surface.skinProfiles.map(\.material.rawValue), [1,2])
        XCTAssertNotNil(selected.surface.skinProfile(for: face.material))
        XCTAssertNil(selected.surface.skinProfile(for: .init(rawValue: 3)))
        XCTAssertThrowsError(try SceneRenderMesh(identifier: id, mesh: mesh, skinRegions: [face,face])) {
            XCTAssertEqual($0 as? SkinSurfaceRegion.Failure, .duplicateMaterial(1))
        }
        XCTAssertThrowsError(try SceneRenderMesh(identifier: id, mesh: mesh, skinRegions: [region(9)]))
        XCTAssertThrowsError(try SceneRenderMesh(identifier: id, mesh: characterMesh(mapped: true),
                                                 skinRegions: [face]))
        let base = try SceneSnapshotRenderer.admittedLogicalResourceBytes([standard], budget: .standard)
        let profileBytes = SkinSurfaceRegion.logicalBytesPerRegion * 2
        XCTAssertEqual(try SceneSnapshotRenderer.admittedLogicalResourceBytes([selected], budget: .standard),
                       base + profileBytes)
        let short = try XCTUnwrap(SceneSnapshotRendererBudget(maximumMeshes: SceneSnapshotRendererBudget.standard.maximumMeshes,
            maximumInstances: SceneSnapshotRendererBudget.standard.maximumInstances,
            maximumResourceBytes: base + profileBytes - 1))
        XCTAssertThrowsError(try SceneSnapshotRenderer.admittedLogicalResourceBytes([selected], budget: short))
    }

    func testExistingSkinnedMappedPathCanOptInWithoutMutatingSource() throws {
        let mesh = try characterMesh(mapped: true)
        let rig = try XCTUnwrap(Skeleton(id: 1, joints: [
            .init(id: 1, parentIndex: nil, restLocal: XCTUnwrap(.init()))
        ], maximumJoints: 1))
        let weight = try XCTUnwrap(SkinBinding.Influences(jointIndices: .zero, weights: [1,0,0,0]))
        let skin = try XCTUnwrap(SkinBinding(skeleton: rig, mesh: mesh,
            influences: Array(repeating: weight, count: mesh.vertices.count)))
        let original = StreetMeshSkin(handle: .init(rawValue: 1), binding: skin, framesInFlight: 1, budgetBytes: 1 << 20)
        let selected = try original.withSkinRegion(region(1))
        XCTAssertNil(original.diffusion)
        XCTAssertFalse(original.usesSurfaceGradients)
        XCTAssertEqual(selected.diffusion?.material.rawValue, 1)
        XCTAssertTrue(selected.usesSurfaceGradients)
        XCTAssertThrowsError(try original.withSkinRegion(region(9)))
    }

    func testMetalRendererAdmitsTwoSkinRegionsAndOneOrdinaryRegion() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let item = try SceneRenderMesh(identifier: XCTUnwrap(.init(rawValue: 9)), mesh: characterMesh(),
                                       skinRegions: [region(1),region(2)])
        let renderer = try SceneSnapshotRenderer(device: device, color: .rgba16Float, meshes: [item])
        XCTAssertEqual(renderer.materialPipelineStatistics.requests, 3)
        XCTAssertEqual(renderer.materialPipelineStatistics.creations, 2)
    }
}
