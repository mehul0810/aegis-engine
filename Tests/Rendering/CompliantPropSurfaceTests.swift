import AegisCore
import AegisMetal
import XCTest

final class CompliantPropSurfaceTests: XCTestCase {
    private func mesh(_ points: [SIMD3<Float>], reversedNormal: Bool = false) throws -> SceneMesh {
        try XCTUnwrap(SceneMesh(vertices: points.map {
            .init(position: $0, normal: reversedNormal ? [0,0,-1] : [0,0,1])
        }, indices: [0,1,2], linearColor: [0.6,0.5,0.4]))
    }

    private func id(_ raw: UInt64) throws -> SceneRenderIdentifier { try XCTUnwrap(.init(rawValue: raw)) }

    private func fixture() throws -> (CompliantPropSurface, SceneRenderInstance) {
        let base = try mesh([[0,0,0],[0.25,0,0],[0,0.25,0]])
        let squeezed = try mesh([[0,0,0],[0.25,0,0],[0,0.15,0]])
        let surface = try CompliantPropSurface(sourceIdentifier: id(1), targetIdentifier: id(2),
            uncompressed: base, compressed: squeezed, pinnedVertices: [0,1], fullCompressionMetres: 0.1,
            maximumVertexDisplacementMetres: 0.11, minimumProjectedAreaRatio: 0.5,
            maximumLogicalMeshBytes: base.logicalByteCount + squeezed.logicalByteCount)
        let pose = try XCTUnwrap(SceneRenderPose(position: XCTUnwrap(.init(meters: .zero)), orientation: .identity))
        let original = try SceneRenderInstance(identifier: id(3), entityIdentifier: id(4),
            meshIdentifier: id(1), previousPose: pose, currentPose: pose)
        return (surface, original)
    }

    func testAcceptedCompressionUsesExistingBlendAndExplicitRigidFallback() throws {
        let (surface, original) = try fixture()
        XCTAssertEqual(surface.source.vertexTarget, surface.target.identifier)
        XCTAssertNil(surface.rigidFallback.vertexTarget)
        XCTAssertEqual(try surface.instance(original, compressionMetres: 0).vertexBlend, 0)
        XCTAssertEqual(try surface.instance(original, compressionMetres: 0.05).vertexBlend, 0.5)
        XCTAssertEqual(try surface.instance(original, compressionMetres: 0.1).vertexBlend, 1)
        let rigid = try surface.instance(original, compressionMetres: 0.1, deformationEnabled: false)
        XCTAssertEqual(rigid.vertexBlend, 0)
        XCTAssertEqual(rigid.identifier, original.identifier)
        XCTAssertEqual(rigid.currentPose, original.currentPose)
        for invalid in [-0.1,0.10001,.nan,.infinity] {
            XCTAssertThrowsError(try surface.instance(original, compressionMetres: invalid))
        }
    }

    func testValidEndpointsCanStillCollapseBetweenSamples() throws {
        let base = try mesh([[0,0,0],[0.25,0,0],[0,0.25,0]])
        // Both endpoints have positive area and identical normals, but
        // linearly interpolated points collapse at exactly half weight.
        let flipped = try mesh([[0,0,0],[-0.25,0,0],[0,-0.25,0]])
        XCTAssertThrowsError(try CompliantPropSurface(sourceIdentifier: id(1), targetIdentifier: id(2),
            uncompressed: base, compressed: flipped, pinnedVertices: [0], fullCompressionMetres: 0.1,
            maximumVertexDisplacementMetres: 0.6, minimumProjectedAreaRatio: 0.1,
            maximumLogicalMeshBytes: 1 << 20)) {
            XCTAssertEqual($0 as? CompliantPropSurface.Failure, .interpolationCollapse(triangle: 0))
        }
    }

    func testInvalidPinnedVertexDisplacementOrNormalRefuseRegistration() throws {
        let base = try mesh([[0,0,0],[0.25,0,0],[0,0.25,0]])
        let compressed = try mesh([[0,0,0],[0.25,0,0],[0,0.15,0]])
        func admit(_ target: SceneMesh, pins: [Int] = [0], displacement: Double = 0.2,
                   budget: Int = 1 << 20) throws -> CompliantPropSurface {
            try .init(sourceIdentifier: id(1), targetIdentifier: id(2), uncompressed: base,
                      compressed: target, pinnedVertices: pins, fullCompressionMetres: 0.1,
                      maximumVertexDisplacementMetres: displacement, minimumProjectedAreaRatio: 0.5,
                      maximumLogicalMeshBytes: budget)
        }
        XCTAssertThrowsError(try admit(compressed, pins: [2]))
        XCTAssertThrowsError(try admit(compressed, displacement: 0.01))
        XCTAssertThrowsError(try admit(mesh([[0,0,0],[0.25,0,0],[0,0.15,0]], reversedNormal: true)))
        XCTAssertThrowsError(try admit(compressed, budget: base.logicalByteCount + compressed.logicalByteCount - 1))
    }
}
