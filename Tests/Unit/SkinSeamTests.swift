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

extension SkinSeamTests {
    private func cuff(splitWeights: Bool = false, lining: Bool = false) throws -> SkinBinding {
        let skeleton = try XCTUnwrap(Skeleton(id: 7, joints: [
            .init(id: 1, parentIndex: nil, restLocal: .init()!),
            .init(id: 2, parentIndex: 0, restLocal: .init()!)
        ], maximumJoints: 2))
        var points = [SceneMesh.Vertex]()
        var faces = [UInt16]()
        var weights = [SkinBinding.Influences]()
        let rows = lining ? 3 : 2
        for i in 0...8 {
            let theta = Float(i%8) * .pi/4
            let radial = SIMD3<Float>(cos(theta),0,sin(theta))
            for j in 0..<rows {
                let y: Float = j > 0 ? Float(j) * -0.012 : (i == 0 || i == 8 ? 0.008 : 0)
                let point = 0.03 * radial + SIMD3<Float>(0,y,0)
                points.append(.init(position: point, normal: radial, uv: [Float(i)/8,Float(j)/Float(rows-1)]))
                let joint: UInt16 = splitWeights && i == 8 ? 1 : 0
                weights.append(try XCTUnwrap(.init(jointIndices: [joint,i == 8 ? 1 : 0,0,0], weights: [1,0,0,0])))
            }
            if i != 0 {
                let stride = UInt16(rows)
                for j in 0..<(rows-1) {
                    let k = UInt16(i*rows+j), p = k-stride
                    faces += [p,k,p+1,p+1,k,k+1]
                }
            }
        }
        let mesh = try XCTUnwrap(SceneMesh(vertices: points, indices: faces, linearColor: .one))
        return try XCTUnwrap(SkinBinding(skeleton: skeleton, mesh: mesh, influences: weights))
    }

    func testRelaxedBoundaryKeepsUVCopiesAndIsIndependentOfTraversal() throws {
        let original = try cuff()
        let loop = Array(stride(from: 0, to: 16, by: 2))
        func fit(_ order: [Int]) throws -> SkinBinding {
            try XCTUnwrap(original.relaxingBoundary(order, iterations: 2, strength: 0.5,
                                                     maximumDisplacementMetres: 0.01))
        }
        let adjusted = try fit(loop)
        XCTAssertEqual(adjusted.mesh, try fit(loop.reversed()).mesh)
        XCTAssertEqual(adjusted.mesh, try fit([16] + loop.dropFirst()).mesh)
        XCTAssertEqual(adjusted.mesh, try fit(Array(loop.dropFirst()) + [16]).mesh)
        XCTAssertEqual(adjusted.influences,original.influences)
        XCTAssertEqual(adjusted.mesh.indices,original.mesh.indices)
        let output = adjusted.mesh.vertices
        XCTAssertEqual(output[0].position,output[16].position)
        XCTAssertEqual(output[0].position.y, 0.0055, accuracy: 0.000001)
        XCTAssertNotEqual(output[0].uv,output[16].uv)
        for i in output.indices {
            XCTAssertEqual(output[i].uv,original.mesh.vertices[i].uv)
            XCTAssertEqual(output[i].normal,original.mesh.vertices[i].normal)
            if i%2 == 1 { XCTAssertEqual(output[i],original.mesh.vertices[i]) }
        }
    }

    func testLiningNeedsAnAdjacentInteriorEdgeAtEveryStation() throws {
        let original = try cuff(lining: true)
        let loop = Array(stride(from: 0, to: 24, by: 3))
        let middle = loop.map { $0+1 }, opposite = loop.map { $0+2 }
        func fit(_ lining: [[Int]]) -> SkinBinding? {
            original.relaxingBoundary(loop, lining: lining, iterations: 2, strength: 0.5,
                                       maximumDisplacementMetres: 0.01)
        }
        for invalid in [[loop],[opposite],[middle,middle],[middle,opposite],[Array(middle.dropFirst())],
                        Array(repeating: middle,count: 4)] {
            XCTAssertNil(fit(invalid))
        }
        let candidate = try XCTUnwrap(fit([middle]))
        XCTAssertEqual(candidate.mesh,fit([middle.reversed()])?.mesh)
        for i in loop {
            XCTAssertNotEqual(candidate.mesh.vertices[i+1].position,original.mesh.vertices[i+1].position)
            XCTAssertEqual(candidate.mesh.vertices[i+2],original.mesh.vertices[i+2])
        }
    }

    func testEveryBridgeNeedsTwoOppositeFacesInsideTheStrip() throws {
        let binding = try cuff(lining: true)
        let loop = Array(stride(from: 0, to: 24, by: 3))
        let interior = loop.map { $0+1 }
        let source = binding.mesh
        for fault in ["missing wedge","flipped pair","extra face"] {
            var indices = source.indices
            switch fault {
            case "missing wedge": indices[2] = 2
            case "flipped pair":
                indices.swapAt(3,4)
                indices.swapAt(6,7)
            default: indices += [1,3,5]
            }
            let mesh = try XCTUnwrap(SceneMesh(vertices: source.vertices, indices: indices, linearColor: .one))
            let invalid = try XCTUnwrap(SkinBinding(skeleton: binding.skeleton, mesh: mesh,
                                                    influences: binding.influences))
            let result = invalid.relaxingBoundary(loop, lining: [interior], iterations: 1,
                                                    strength: 0, maximumDisplacementMetres: 0)
            XCTAssertTrue(result == nil, fault)
        }
    }

    func testTessellationCanChangeBeyondTheSelectedStrip() throws {
        let binding = try cuff(lining: true)
        let loop = Array(stride(from: 0, to: 24, by: 3))
        let source = binding.mesh
        var faces = source.indices
        // One triangle connects three lining vertices on the unselected
        // side of the band. The selected strip is still continuous.
        faces.replaceSubrange(6..<12, with: [1,4,7,1,7,5])
        faces.replaceSubrange(18..<24, with: [1,5,2,5,7,8])
        let mesh = try XCTUnwrap(SceneMesh(vertices: source.vertices, indices: faces, linearColor: .one))
        let skin = try XCTUnwrap(SkinBinding(skeleton: binding.skeleton, mesh: mesh,
                                            influences: binding.influences))
        let lining = [loop.map { $0+1 }]
        XCTAssertNotNil(skin.relaxingBoundary(loop, lining: lining, iterations: 1,
                                              strength: 0.5, maximumDisplacementMetres: 0.01))
        // The same ear interrupting the selected strip would leave its
        // middle rim vertex without any connection to the lining.
        faces = source.indices
        faces.replaceSubrange(0..<6, with: [0,3,6,0,6,4])
        faces.replaceSubrange(12..<18, with: [0,4,1,4,6,7])
        let invalid = try XCTUnwrap(SceneMesh(vertices: source.vertices, indices: faces, linearColor: .one))
        let broken = try XCTUnwrap(SkinBinding(skeleton: binding.skeleton, mesh: invalid,
                                              influences: binding.influences))
        XCTAssertNil(broken.relaxingBoundary(loop, lining: lining, iterations: 1,
                                              strength: 0.5, maximumDisplacementMetres: 0.01))
    }

    func testDetachedTrianglesAndAReversedAnnulusAreRejected() throws {
        let binding = try cuff()
        let loop = Array(stride(from: 0, to: 16, by: 2))
        func fit(_ mesh: SceneMesh, strength: Float) throws -> SkinBinding? {
            let skin = try XCTUnwrap(SkinBinding(skeleton: binding.skeleton, mesh: mesh,
                                                 influences: binding.influences))
            return skin.relaxingBoundary(loop, iterations: 1, strength: strength, maximumDisplacementMetres: 0.01)
        }
        let source = binding.mesh
        let wedges = source.indices.enumerated().compactMap { $0.offset%6 < 3 ? $0.element : nil }
        let disconnected = try XCTUnwrap(SceneMesh(vertices: source.vertices, indices: wedges, linearColor: .one))
        XCTAssertNil(try fit(disconnected, strength: 0))
        // A full step inverts this 2 mm strip while keeping all faces nondegenerate.
        let points = source.vertices.enumerated().map { i, p -> SceneMesh.Vertex in
            let radius: Float = i%2 == 0 ? 0.03 : 0.028
            return .init(position: p.normal * radius, normal: p.normal, uv: p.uv)
        }
        let thin = try XCTUnwrap(SceneMesh(vertices: points, indices: source.indices, linearColor: .one))
        XCTAssertNil(try fit(thin, strength: 1))
        XCTAssertNotNil(try fit(thin, strength: 0.125))
    }

    func testRelaxationRejectsInvalidEdgesBudgetsAndDivergentWeights() throws {
        let original = try cuff()
        let loop = Array(stride(from: 0, to: 16, by: 2))
        func fit(_ binding: SkinBinding, _ order: [Int], _ count: Int = 2,
                 _ weight: Float = 0.5, _ limit: Float = 0.01) -> SkinBinding? {
            binding.relaxingBoundary(order, iterations: count, strength: weight, maximumDisplacementMetres: limit)
        }
        for bad in [[0,2,4,6],[0,2,3,1],[0,2,4,16],[0,2,-1,6],[2,4,6,Int.max],
                    Array(repeating: 0, count: 257)] {
            XCTAssertNil(fit(original,bad))
        }
        XCTAssertNil(fit(try cuff(splitWeights: true),loop))
        XCTAssertNil(fit(original,loop,0))
        XCTAssertNil(fit(original,loop,9))
        XCTAssertNil(fit(original,loop,1,.nan))
        XCTAssertNil(fit(original,loop,1,1,.infinity))
        XCTAssertNil(fit(original,loop,2,0.5,0.001))
        XCTAssertEqual(fit(original,loop,1,0,0)?.mesh,original.mesh)
        XCTAssertNotNil(fit(original,loop))
    }
}
