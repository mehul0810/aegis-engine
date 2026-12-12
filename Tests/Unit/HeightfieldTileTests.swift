import AegisCore
import simd
import XCTest

final class HeightfieldTileTests: XCTestCase {
    private func makeTile(origin: WorldPosition, cellsX: Int = 2, cellsZ: Int = 2,
                          spacing: SIMD2<Float> = [1, 1],
                          height: (Int, Int) -> Float) throws -> HeightfieldTile {
        var halo: [Float] = []
        for z in -1...cellsZ + 1 {
            for x in -1...cellsX + 1 { halo.append(height(x, z)) }
        }
        return try XCTUnwrap(HeightfieldTile(origin: origin, cellsX: cellsX, cellsZ: cellsZ,
                                             spacing: spacing, haloHeights: halo))
    }

    func testMeshUsesUpwardTriangleWindingAndSurfaceMatchesBothTrianglePlanes() throws {
        let origin = try XCTUnwrap(WorldPosition(meters: [1e12, 10, -1e12]))
        let tile = try makeTile(origin: origin, cellsX: 1, cellsZ: 1, spacing: [2, 3]) { x, z in
            x == 1 && z == 1 ? 6 : 0
        }
        let material = try XCTUnwrap(SceneMesh.MetallicRoughness(metallic: 0.1, roughness: 0.8))
        let mesh = try XCTUnwrap(tile.mesh(linearColor: [0.2, 0.3, 0.4], metallicRoughness: material))
        XCTAssertEqual(tile.origin, origin)
        XCTAssertEqual(mesh.indices, [0, 2, 1, 1, 2, 3])
        XCTAssertEqual(mesh.metallicRoughness, material)
        for index in stride(from: 0, to: mesh.indices.count, by: 3) {
            let a = mesh.vertices[Int(mesh.indices[index])].position
            let b = mesh.vertices[Int(mesh.indices[index + 1])].position
            let c = mesh.vertices[Int(mesh.indices[index + 2])].position
            XCTAssertGreaterThan(simd_cross(b - a, c - a).y, 0)
        }
        let first = try XCTUnwrap(tile.surface(localX: 0.5, localZ: 0.75))
        XCTAssertEqual(first.localHeight, 0, accuracy: 1e-12)
        XCTAssertEqual(first.normal, [0, 1, 0])
        let second = try XCTUnwrap(tile.surface(localX: 1.5, localZ: 2.25))
        XCTAssertEqual(second.localHeight, 3, accuracy: 1e-12)
        let expected = simd_normalize(SIMD3<Float>(-3, 1, -2))
        XCTAssertEqual(second.normal.x, expected.x, accuracy: 1e-6)
        XCTAssertEqual(second.normal.y, expected.y, accuracy: 1e-6)
        XCTAssertEqual(second.normal.z, expected.z, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(tile.surface(localX: 2, localZ: 3)).localHeight, 6)
        XCTAssertEqual(try XCTUnwrap(tile.surface(localX: 1, localZ: 1.5)).localHeight, 0)
        XCTAssertNil(tile.mesh(linearColor: [1, .nan, 0]))
    }

    func testNeighboringTilesShareBoundaryHeightsAndHaloNormals() throws {
        let westOrigin = try XCTUnwrap(WorldPosition(meters: [1e12, 50, -1e12]))
        let eastOrigin = try XCTUnwrap(westOrigin.offset(by: [2, 0, 0]))
        func globalHeight(_ x: Int, _ z: Int) -> Float { Float(x * x + x * z + z) / 10 }
        let west = try makeTile(origin: westOrigin) { globalHeight($0, $1) }
        let east = try makeTile(origin: eastOrigin) { globalHeight($0 + 2, $1) }
        let westMesh = try XCTUnwrap(west.mesh(linearColor: [1, 1, 1]))
        let eastMesh = try XCTUnwrap(east.mesh(linearColor: [1, 1, 1]))
        for z in 0...2 {
            let left = westMesh.vertices[z * 3 + 2]
            let right = eastMesh.vertices[z * 3]
            XCTAssertEqual(left.position.y, right.position.y)
            XCTAssertEqual(left.normal, right.normal)
            XCTAssertEqual(westOrigin.meters.x + Double(left.position.x),
                           eastOrigin.meters.x + Double(right.position.x))
        }
        for z in [0.0, 0.25, 1.0, 1.75, 2.0] {
            let westHeight = try XCTUnwrap(west.surface(localX: 2, localZ: z)).localHeight
            let eastHeight = try XCTUnwrap(east.surface(localX: 0, localZ: z)).localHeight
            XCTAssertEqual(westHeight, eastHeight, accuracy: 1e-12)
        }
    }

    func testRejectsMalformedDimensionsSamplesSpacingAndDegenerateGeometry() throws {
        let origin = try XCTUnwrap(WorldPosition(meters: .zero))
        func tile(_ x: Int, _ z: Int, _ spacing: SIMD2<Float>, _ samples: [Float]) -> HeightfieldTile? {
            HeightfieldTile(origin: origin, cellsX: x, cellsZ: z, spacing: spacing, haloHeights: samples)
        }
        let flat = [Float](repeating: 0, count: 16)
        XCTAssertNil(tile(0, 1, [1, 1], flat))
        XCTAssertNil(tile(Int.max, Int.max, [1, 1], []))
        XCTAssertNil(tile(2048, 2048, [1, 1], []))
        XCTAssertNil(tile(1, 1, [1, 1], []))
        let invalidSpacings: [SIMD2<Float>] = [[0, 1], [1, -1], [.nan, 1], [1, .infinity], [1025, 1],
                                               [.leastNonzeroMagnitude, 1]]
        for spacing in invalidSpacings {
            XCTAssertNil(tile(1, 1, spacing, flat))
        }
        for invalid in [Float.nan, .infinity, -.infinity] {
            var samples = flat
            samples[0] = invalid
            XCTAssertNil(tile(1, 1, [1, 1], samples))
        }
        var tooHigh = flat
        tooHigh[5] = 1025
        XCTAssertNil(tile(1, 1, [1, 1], tooHigh))
        let valid = try XCTUnwrap(tile(1, 1, [1, 1], flat))
        for (x, z) in [(-0.001, 0.0), (0.0, -0.001), (1.001, 0.0), (0.0, 1.001),
                       (.nan, 0.0), (0.0, .infinity)] {
            XCTAssertNil(valid.surface(localX: x, localZ: z))
        }
    }

    func testMaximumIndexBudgetAndExtremeFiniteHaloRemainBounded() throws {
        let origin = try XCTUnwrap(WorldPosition(meters: [-1e12, 0, 1e12]))
        let tile = try makeTile(origin: origin, cellsX: 64, cellsZ: 32) { _, _ in 0 }
        let mesh = try XCTUnwrap(tile.mesh(linearColor: [1, 1, 1]))
        XCTAssertEqual(mesh.indices.count, SceneMesh.indexLimit)
        XCTAssertEqual(mesh.vertices.count, 65 * 33)
        XCTAssertEqual(try XCTUnwrap(tile.surface(localX: 64, localZ: 32)).localHeight, 0)
        XCTAssertNil(HeightfieldTile(origin: origin, cellsX: 65, cellsZ: 32, spacing: [1, 1], haloHeights: []))
        var halo = [Float](repeating: 0, count: 16)
        halo[4] = -.greatestFiniteMagnitude
        halo[1] = .greatestFiniteMagnitude
        let steep = try XCTUnwrap(HeightfieldTile(origin: origin, cellsX: 1, cellsZ: 1,
                                                  spacing: [1, 1], haloHeights: halo))
        let normal = try XCTUnwrap(steep.mesh(linearColor: [1, 1, 1])).vertices[0].normal
        XCTAssertTrue(normal.x.isFinite && normal.y.isFinite && normal.z.isFinite)
        XCTAssertEqual(simd_length(normal), 1, accuracy: 1e-6)
    }
}
