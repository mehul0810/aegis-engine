import AegisCore
import simd
import XCTest

final class SkinSeamTests: XCTestCase {
    func testRestAndMotionMatchWithoutLosingChartOrAcceptingAFold() throws {
        func patch(x: Float, joint: UInt16 = 0, id: UInt64 = 2) throws -> SkinBinding {
            let skeleton = try XCTUnwrap(Skeleton(id: id, joints: [
                .init(id: 1, parentIndex: nil, restLocal: .init()!),
                .init(id: 2, parentIndex: 0, restLocal: .init()!)
            ], maximumJoints: 2))
            let vertices = [SIMD3<Float>(x,0,0),[0.01,0,0],[0,0.01,0]].map {
                SceneMesh.Vertex(position: $0, normal: [0,0,1], uv: [x+0.1,0])
            }
            let material = try XCTUnwrap(SceneMesh.Material(handle: .init(rawValue: 1), linearColor: .one))
            let m = try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0,1,2], materials: [material],
                submeshes: [.init(indexRange: 0..<3, material: material.handle)!]))
            let row = try XCTUnwrap(SkinBinding.Influences(jointIndices: [joint,0,0,0], weights: [1,0,0,0]))
            return try XCTUnwrap(SkinBinding(skeleton: skeleton, mesh: m, influences: [row,row,row]))
        }
        let edge = try patch(x: 0)
        let body = try patch(x: 0.003, joint: 1)
        let corrected = try XCTUnwrap(edge.stitched(to: body, vertices: [0:0], maximumGapMetres: 0.004))
        XCTAssertEqual(corrected.mesh.vertices[0].position, body.mesh.vertices[0].position)
        XCTAssertEqual(corrected.influences[0], body.influences[0])
        XCTAssertEqual(corrected.mesh.vertices[0].uv, edge.mesh.vertices[0].uv)
        XCTAssertEqual(corrected.influences[1],edge.influences[1])
        let pose = try XCTUnwrap(body.skeleton.pose(localTransforms: [
            .init()!, .init(translation: [0,0.07,0.03])!
        ]))
        func point(_ binding: SkinBinding) throws -> SIMD4<Float> {
            let palette = try XCTUnwrap(binding.palette(for: pose))
            let row = binding.influences[0]
            let p = SIMD4<Float>(binding.mesh.vertices[0].position,1)
            return (0..<4).reduce(.zero) { sum, i in
                sum + (palette[Int(row.jointIndices[i])] * p) * row.weights[i]
            }
        }
        XCTAssertGreaterThan(try simd_distance(point(edge),point(body)),0.07)
        XCTAssertEqual(try point(corrected),try point(body))
        for map in [[0:1],[1:9],[-1:0],[Int.max:0],[:]] {
            XCTAssertNil(edge.stitched(to: body, vertices: map, maximumGapMetres: 0.02))
        }
        XCTAssertNil(try edge.stitched(to: patch(x: 0.018), vertices: [0:0], maximumGapMetres: 0.02))
        XCTAssertNil(try edge.stitched(to: patch(x: 0,id: 3), vertices: [0:0], maximumGapMetres: 0.02))
        XCTAssertNil(edge.stitched(to: body, vertices: [0:0], maximumGapMetres: 0.001))
        XCTAssertNil(edge.stitched(to: body, vertices: [0:0], maximumGapMetres: .nan))
    }
}
