import AegisCore
import simd
import XCTest

final class HeightfieldTileLODTests: XCTestCase {
    private func tile(origin: WorldPosition, cellsX: Int, cellsZ: Int, spacing: Float,
                      gridX: Int, gridZ: Int, step: Int,
                      mismatch: Bool = false) throws -> HeightfieldTile {
        var samples: [Float] = []
        for z in -1...cellsZ + 1 {
            for x in -1...cellsX + 1 {
                let gx = gridX + x * step, gz = gridZ + z * step
                let bump: Float = mismatch && x == 0 && z == 0 ? 1 : 0
                samples.append(Float(gx * gx + 2 * gz * gz + gx * gz) * 0.03 + bump)
            }
        }
        return try XCTUnwrap(HeightfieldTile(origin: origin, cellsX: cellsX, cellsZ: cellsZ,
                                             spacing: [spacing, spacing], haloHeights: samples))
    }

    private func boundary(_ edge: HeightfieldTile.Edge, step: Int, width: Int, height: Int) -> (Int, Int) {
        switch edge {
        case .north: (step, 0)
        case .south: (step, height)
        case .west: (0, step)
        case .east: (width, step)
        }
    }

    func testAllDirectionsMatchCoarseEdgeAndTriangleQueriesAtLargeOrigin() throws {
        let origin = try XCTUnwrap(WorldPosition(meters: [1e12, 500, -1e12]))
        let fine = try tile(origin: origin, cellsX: 4, cellsZ: 4, spacing: 1,
                            gridX: 0, gridZ: 0, step: 1)
        let original = try XCTUnwrap(fine.mesh(linearColor: [1, 1, 1]))
        let cases: [(HeightfieldTile.Edge, HeightfieldTile.Edge, Int, Int)] = [
            (.east, .west, 4, 0), (.west, .east, -4, 0),
            (.north, .south, 0, -4), (.south, .north, 0, 4)
        ]
        for (edge, opposite, offsetX, offsetZ) in cases {
            let coarseOrigin = try XCTUnwrap(origin.offset(by: [Double(offsetX), 0, Double(offsetZ)]))
            let coarse = try tile(origin: coarseOrigin, cellsX: 2, cellsZ: 2, spacing: 2,
                                  gridX: offsetX, gridZ: offsetZ, step: 2)
            let transitioned = try XCTUnwrap(fine.transitioning(edge: edge, toCoarser: coarse))
            let mesh = try XCTUnwrap(transitioned.mesh(linearColor: [1, 1, 1]))
            let coarseMesh = try XCTUnwrap(coarse.mesh(linearColor: [1, 1, 1]))
            XCTAssertLessThan(mesh.indices.count, original.indices.count)
            for t in 0...4 {
                let p = boundary(edge, step: t, width: 4, height: 4)
                let index = p.1 * 5 + p.0
                if t.isMultiple(of: 2) {
                    let q = boundary(opposite, step: t / 2, width: 2, height: 2)
                    let coarseVertex = coarseMesh.vertices[q.1 * 3 + q.0]
                    XCTAssertEqual(mesh.vertices[index].position.y, coarseVertex.position.y)
                    XCTAssertEqual(mesh.vertices[index].normal, coarseVertex.normal)
                } else {
                    XCTAssertFalse(mesh.indices.contains(UInt16(index)), "The odd fine edge vertex must not be indexed")
                    let q0 = boundary(opposite, step: t / 2, width: 2, height: 2)
                    let q1 = boundary(opposite, step: t / 2 + 1, width: 2, height: 2)
                    let before = coarseMesh.vertices[q0.1 * 3 + q0.0]
                    let after = coarseMesh.vertices[q1.1 * 3 + q1.0]
                    XCTAssertEqual(mesh.vertices[index].position.y, (before.position.y + after.position.y) * 0.5)
                    let expected = simd_normalize(before.normal + after.normal)
                    XCTAssertEqual(mesh.vertices[index].normal.x, expected.x, accuracy: 1e-6)
                    XCTAssertEqual(mesh.vertices[index].normal.y, expected.y, accuracy: 1e-6)
                    XCTAssertEqual(mesh.vertices[index].normal.z, expected.z, accuracy: 1e-6)
                }
            }
            for t in 0...16 {
                let along = Double(t) / 4
                let finePoint: (Double, Double), coarsePoint: (Double, Double)
                switch edge {
                case .east: finePoint = (4, along); coarsePoint = (0, along)
                case .west: finePoint = (0, along); coarsePoint = (4, along)
                case .north: finePoint = (along, 0); coarsePoint = (along, 4)
                case .south: finePoint = (along, 4); coarsePoint = (along, 0)
                }
                let a = try XCTUnwrap(transitioned.surface(localX: finePoint.0, localZ: finePoint.1))
                let b = try XCTUnwrap(coarse.surface(localX: coarsePoint.0, localZ: coarsePoint.1))
                XCTAssertEqual(a.localHeight, b.localHeight, accuracy: 1e-10)
                XCTAssertGreaterThan(a.normal.y, 0)
            }
            for index in stride(from: 0, to: mesh.indices.count, by: 3) {
                let a = mesh.vertices[Int(mesh.indices[index])].position
                let b = mesh.vertices[Int(mesh.indices[index + 1])].position
                let c = mesh.vertices[Int(mesh.indices[index + 2])].position
                XCTAssertGreaterThan(simd_cross(b - a, c - a).y, 0)
            }
            for z in 0...16 {
                for x in 0...16 {
                    let point = SIMD2<Double>(Double(x) / 4, Double(z) / 4)
                    let expected = try XCTUnwrap(triangleHeight(mesh, at: point))
                    let actual = try XCTUnwrap(transitioned.surface(localX: point.x, localZ: point.y))
                    XCTAssertEqual(actual.localHeight, expected, accuracy: 1e-9)
                }
            }
            // Non-edge points compare the query's face normal with the actual emitted mesh.
            for z in 0..<16 {
                for x in 0..<16 {
                    let point = SIMD2<Double>((Double(x) + 0.13) / 4, (Double(z) + 0.37) / 4)
                    let expected = try XCTUnwrap(triangleNormal(mesh, at: point))
                    let actual = try XCTUnwrap(transitioned.surface(localX: point.x, localZ: point.y)).normal
                    XCTAssertEqual(actual.x, expected.x, accuracy: 1e-6)
                    XCTAssertEqual(actual.y, expected.y, accuracy: 1e-6)
                    XCTAssertEqual(actual.z, expected.z, accuracy: 1e-6)
                }
            }
            XCTAssertNil(transitioned.transitioning(edge: .north, toCoarser: coarse))
        }
        XCTAssertEqual(try XCTUnwrap(fine.mesh(linearColor: [1, 1, 1])), original)
    }

    private func triangleHeight(_ mesh: SceneMesh, at point: SIMD2<Double>) -> Double? {
        for i in stride(from: 0, to: mesh.indices.count, by: 3) {
            let a = SIMD3<Double>(mesh.vertices[Int(mesh.indices[i])].position)
            let b = SIMD3<Double>(mesh.vertices[Int(mesh.indices[i + 1])].position)
            let c = SIMD3<Double>(mesh.vertices[Int(mesh.indices[i + 2])].position)
            let bx = b.x - a.x, bz = b.z - a.z, cx = c.x - a.x, cz = c.z - a.z
            let px = point.x - a.x, pz = point.y - a.z, det = bx * cz - bz * cx
            let u = (px * cz - pz * cx) / det, v = (bx * pz - bz * px) / det
            if u >= -1e-12, v >= -1e-12, u + v <= 1 + 1e-12 {
                return a.y + u * (b.y - a.y) + v * (c.y - a.y)
            }
        }
        return nil
    }

    private func triangleNormal(_ mesh: SceneMesh, at point: SIMD2<Double>) -> SIMD3<Float>? {
        for i in stride(from: 0, to: mesh.indices.count, by: 3) {
            let a = mesh.vertices[Int(mesh.indices[i])].position
            let b = mesh.vertices[Int(mesh.indices[i + 1])].position
            let c = mesh.vertices[Int(mesh.indices[i + 2])].position
            let bx = Double(b.x - a.x), bz = Double(b.z - a.z)
            let cx = Double(c.x - a.x), cz = Double(c.z - a.z)
            let px = point.x - Double(a.x), pz = point.y - Double(a.z), det = bx * cz - bz * cx
            let u = (px * cz - pz * cx) / det, v = (bx * pz - bz * px) / det
            if u >= -1e-12, v >= -1e-12, u + v <= 1 + 1e-12 {
                return simd_normalize(simd_cross(b - a, c - a))
            }
        }
        return nil
    }

    func testRejectsWrongOriginSpacingHeightsExtentAndUnrepresentableWorld() throws {
        let origin = try XCTUnwrap(WorldPosition(meters: [1e12, 0, -1e12]))
        let fine = try tile(origin: origin, cellsX: 4, cellsZ: 4, spacing: 1,
                            gridX: 0, gridZ: 0, step: 1)
        let eastOrigin = try XCTUnwrap(origin.offset(by: [4, 0, 0]))
        let wrongOrigin = try XCTUnwrap(origin.offset(by: [5, 0, 0]))
        let wrongHeight = try tile(origin: eastOrigin, cellsX: 2, cellsZ: 2, spacing: 2,
                                   gridX: 4, gridZ: 0, step: 2, mismatch: true)
        XCTAssertNil(fine.transitioning(edge: .east, toCoarser: wrongHeight))
        let misplaced = try tile(origin: wrongOrigin, cellsX: 2, cellsZ: 2, spacing: 2,
                                 gridX: 4, gridZ: 0, step: 2)
        XCTAssertNil(fine.transitioning(edge: .east, toCoarser: misplaced))
        let wrongSpacing = try tile(origin: eastOrigin, cellsX: 2, cellsZ: 2, spacing: 1,
                                    gridX: 4, gridZ: 0, step: 1)
        XCTAssertNil(fine.transitioning(edge: .east, toCoarser: wrongSpacing))
        let short = try tile(origin: eastOrigin, cellsX: 2, cellsZ: 1, spacing: 2,
                             gridX: 4, gridZ: 0, step: 2)
        XCTAssertNil(fine.transitioning(edge: .east, toCoarser: short))
        let raisedOrigin = try XCTUnwrap(origin.offset(by: [4, 1, 0]))
        let raised = try tile(origin: raisedOrigin, cellsX: 2, cellsZ: 2, spacing: 2,
                              gridX: 4, gridZ: 0, step: 2)
        XCTAssertNil(fine.transitioning(edge: .east, toCoarser: raised))
        let huge = try XCTUnwrap(WorldPosition(meters: [1e30, 0, 1e30]))
        let nonRepresentableFine = try tile(origin: huge, cellsX: 4, cellsZ: 4, spacing: 1,
                                            gridX: 0, gridZ: 0, step: 1)
        let nonRepresentableCoarse = try tile(origin: huge, cellsX: 2, cellsZ: 2, spacing: 2,
                                              gridX: 4, gridZ: 0, step: 2)
        XCTAssertNil(nonRepresentableFine.transitioning(edge: .east, toCoarser: nonRepresentableCoarse))

        // Along-edge Z remains representable, but fine X extent and the adjacent
        // origin collapse to the same Double. This must not appear adjacent.
        let hugeX = try XCTUnwrap(WorldPosition(meters: [1e30, 0, 0]))
        let fineX = try tile(origin: hugeX, cellsX: 4, cellsZ: 4, spacing: 1,
                             gridX: 0, gridZ: 0, step: 1)
        let collapsedEast = try tile(origin: hugeX, cellsX: 2, cellsZ: 2, spacing: 2,
                                     gridX: 4, gridZ: 0, step: 2)
        XCTAssertNil(fineX.transitioning(edge: .east, toCoarser: collapsedEast))
        // The symmetric case retains X increments while Z collapses.
        let hugeZ = try XCTUnwrap(WorldPosition(meters: [0, 0, 1e30]))
        let fineZ = try tile(origin: hugeZ, cellsX: 4, cellsZ: 4, spacing: 1,
                             gridX: 0, gridZ: 0, step: 1)
        let collapsedNorth = try tile(origin: hugeZ, cellsX: 2, cellsZ: 2, spacing: 2,
                                      gridX: 0, gridZ: -4, step: 2)
        XCTAssertNil(fineZ.transitioning(edge: .north, toCoarser: collapsedNorth))
    }
}
