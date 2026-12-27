import AegisCore
@testable import AegisAssets
import XCTest

final class StaticMeshPlanarLODTests: XCTestCase {
    typealias Vertex = SceneMesh.Vertex
    private let indices: [UInt16] = [4,0,1, 1,2,4, 3,4,2, 4,3,0]
    private let tangent: SIMD4<Float> = [1,0,0,1]

    private func vertices(x: Float = 0) -> [Vertex] {
        let coordinates: [SIMD2<Float>] = [[0,0], [1,0], [1,1], [0,1], [0.5,0.5]]
        return coordinates.map { uv in
            Vertex(position: [uv.x + x, uv.y, 0], normal: [0,0,1], uv: uv, tangent: tangent)
        }
    }

    private func mesh(_ vertices: [Vertex], _ indices: [UInt16], ends: [Int] = []) throws -> SceneMesh {
        let h = SceneMesh.MaterialHandle(rawValue: 7)
        let material = try XCTUnwrap(SceneMesh.Material(handle: h, linearColor: [0.3,0.7,0.2]))
        var first = 0
        let parts = try (ends + [indices.count]).map { end in
            defer { first = end }
            return try XCTUnwrap(SceneMesh.Submesh(indexRange: first..<end, material: h))
        }
        return try XCTUnwrap(SceneMesh(vertices: vertices, indices: indices, materials: [material], submeshes: parts))
    }

    private func refused(_ mesh: SceneMesh, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try StaticMeshPlanarLOD.reduce(mesh), file: file, line: line) { error in
            XCTAssertTrue(error is StaticMeshPlanarLOD.Failure, file: file, line: line)
        }
    }

    func testOppositeWindingAndReorderedTrianglesKeepSourceRangesAndHandles() throws {
        let extra = Vertex(position: [8,9,10], normal: [0,0,1], uv: .zero, tangent: tangent)
        let vertices = self.vertices() + [extra] + self.vertices(x: 2)
        let reversed: [UInt16] = [10,9,8, 10,7,6, 10,8,7, 10,6,9]
        let source = try mesh(vertices, indices + reversed, ends: [12])
        let reduced = try StaticMeshPlanarLOD.reduce(source)
        XCTAssertEqual(reduced.vertices, [0,1,2,3,5,6,7,8,9].map { vertices[$0] })
        XCTAssertEqual(reduced.indices, [0,1,2,0,2,3,5,8,7,5,7,6])
        XCTAssertEqual(reduced.materials, source.materials)
        XCTAssertEqual(reduced.submeshes.map(\.indexRange), [0..<6,6..<12])
        XCTAssertEqual(reduced.submeshes.map(\.material), source.submeshes.map(\.material))
        XCTAssertEqual(try StaticMeshPlanarLOD.reduce(source), reduced)
        let packed = try StaticMeshBinaryPack.encode(reduced)
        XCTAssertEqual(try StaticMeshPack.decode(packed), reduced)
        refused(reduced)
    }

    func testRefusesIncompleteFansReusedCentersAndSubmeshSeams() throws {
        let v = vertices()
        refused(try mesh(v, Array(indices.prefix(9))))
        refused(try mesh(v, indices, ends: [6]))
        refused(try mesh(v, indices + [0,4,1]))
        refused(try mesh(v, indices + [0,1,2])) // existing diagonal
        refused(try mesh(v, Array(indices.prefix(3)) + [0,1,3] + Array(indices.dropFirst(3))))
        refused(try mesh(v, Array(indices.prefix(9)) + [0,3,4])) // flipped edge
        refused(try mesh(v, [4,0,1,4,1,0,4,2,3,4,3,2])) // two cycles
        refused(try mesh(v, Array(indices.prefix(9)) + [4,0,1]))
    }

    func testDisplacedCentersAndChangingAttributesCannotDisappear() throws {
        let v = vertices()
        for replacement in [
            Vertex(position: [0.5,0.5,0.0001], normal: [0,0,1], uv: v[4].uv, tangent: tangent),
            Vertex(position: [0.5,0.49,0], normal: [0,0,1], uv: v[4].uv, tangent: tangent),
            Vertex(position: v[4].position, normal: [0,0,1], uv: [0.5,0.49], tangent: tangent),
            Vertex(position: v[4].position, normal: [0,0.01,1], uv: v[4].uv, tangent: tangent),
            Vertex(position: v[4].position, normal: [0,0,1], uv: v[4].uv, tangent: [1,0,0,-1]),
            Vertex(position: v[4].position, normal: [0,0,1], uv: v[4].uv)
        ] {
            refused(try mesh(Array(v.prefix(4)) + [replacement], indices))
        }
        var small = v
        // 1 + 2^-80 rounds to 1 even in Double. A rounded midpoint alone is insufficient.
        small[0] = Vertex(position: v[0].position, normal: [0,0,1], uv: [0x1p-80,0], tangent: tangent)
        refused(try mesh(small, indices))
    }

    func testReserveDiagonalOnceAndDoNotReorderNeighboringTriangles() throws {
        let v = vertices()
        let more = v + [v[4]]
        let doubled = indices + indices.map { $0 == 4 ? 5 : $0 }
        let reduced = try StaticMeshPlanarLOD.reduce(mesh(more, doubled))
        XCTAssertEqual(reduced.indices, [0,1,2,0,2,3] + indices)
        XCTAssertEqual(reduced.vertices, v)
    }

    func testFloatOffsetRoundingMustNotTurnACollinearFanIntoAFace() throws {
        let center = SIMD3<Double>(1, 1, 0)
        let u = SIMD3<Double>(20_765_711, 27_629_601, 0)
        let v = SIMD3<Double>(3_611_428, 4_805_148, 0)
        XCTAssertEqual(u, v * 5.75)
        let points = [u, v, -u, -v, .zero].map { offset in
            Vertex(position: SIMD3<Float>((center + offset) / 32768), normal: [0,0,1])
        }
        let triangles: [UInt16] = [4,0,1, 4,1,2, 4,2,3, 4,3,0]
        // The default policy may already refuse this on some math backends.
        // On others, subtracting the centre in Float rounds the first cross
        // to 0.0078125. Neither path may produce an optimized pack.
        if let input = SceneMesh(vertices: points, indices: triangles, linearColor: [1,1,1]) {
            XCTAssertThrowsError(try StaticMeshPlanarLOD.reduce(input)) {
                XCTAssertEqual($0 as? GLTFStaticMeshCompilerError, .invalidGeometry)
            }
        }
    }

    func testWholeIndexBudget() throws {
        let count = SceneMesh.indexLimit / 12
        // Coincident perimeter storage is shared, with one centre per fan.
        let v = vertices()
        var draws = [UInt16]()
        for k in 0..<count {
            draws += indices.map { $0 == 4 ? UInt16(k + 4) : $0 }
        }
        let source = try mesh(Array(v.prefix(4)) + Array(repeating: v[4], count: count), draws)
        XCTAssertEqual(source.indices.count, SceneMesh.indexLimit)
        let reduced = try StaticMeshPlanarLOD.reduce(source)
        XCTAssertEqual(reduced.indices.count, SceneMesh.indexLimit - 6)
        XCTAssertEqual(reduced.vertices.count, source.vertices.count - 1)
    }
}
