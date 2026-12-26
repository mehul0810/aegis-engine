import AegisCore
import simd
import XCTest

final class SkinPatchTests: XCTestCase {
    private typealias Point = SIMD3<Float>

    private func patch(_ p: [Point], _ indices: [UInt16],
                       normals: [Point] = [], mixed: Bool = false) throws -> SkinBinding {
        let rig = try XCTUnwrap(Skeleton(id: 9, joints: [
            .init(id: 1, parentIndex: nil, restLocal: .init()!),
            .init(id: 2, parentIndex: 0, restLocal: .init()!)
        ], maximumJoints: 2))
        let vertices = p.enumerated().map { i, point in
            SceneMesh.Vertex(position: point, normal: i < normals.count ? simd_normalize(normals[i]) : [0,0,1],
                             uv: [i == 0 ? 0 : 1,0.5])
        }
        let m = try [UInt16(1),2].map {
            try XCTUnwrap(SceneMesh.Material(handle: .init(rawValue: $0),linearColor: .one))
        }
        let mesh = try XCTUnwrap(SceneMesh(vertices: vertices,indices: indices,materials: m,
            submeshes: [.init(indexRange: 0..<3,material: m[0].handle)!,
                        .init(indexRange: 3..<indices.count,material: m[1].handle)!],
            trianglePolicy: .fineDetail))
        let rows = vertices.indices.map { i in
            SkinBinding.Influences(jointIndices: [mixed && i == 1 ? 1 : 0,0,0,0],weights: [1,0,0,0])!
        }
        return try XCTUnwrap(SkinBinding(skeleton: rig,mesh: mesh,influences: rows))
    }

    private let points: [Point] = [[-0.01,0,0],[0.01,0,0],[0,0.01,0],[0,-0.01,0]]
    private let split: [UInt16] = [0,1,2,1,0,3]
    private let curved: [Point] = [[-0.25,0,1],[0.25,0,1]]

    func testOppositeFacesShareOneBoundedSampleAcrossMaterialBoundary() throws {
        let source = try patch(points,split,normals: curved)
        let next = try XCTUnwrap(source.refiningPatch(at: [0,1], maximumInsertions: 1,
            maximumLiftMetres: 0.00055, strength: 1))
        XCTAssertEqual(Array(next.mesh.vertices.dropLast()),source.mesh.vertices)
        XCTAssertEqual(next.mesh.materials,source.mesh.materials)
        XCTAssertEqual(next.mesh.submeshes.map(\.indexRange),[0..<6,6..<12])
        XCTAssertEqual(next.mesh.submeshes.map(\.material),source.mesh.submeshes.map(\.material))
        XCTAssertEqual(next.mesh.indices,[0,4,2,4,1,2,1,4,3,4,0,3])
        XCTAssertEqual(next.influences,source.influences + [source.influences[0]])
        let v = next.mesh.vertices[4]
        XCTAssertEqual(v.uv,[0.5,0.5])
        XCTAssertEqual(v.position.z,0.00055,accuracy: 1e-8)
        XCTAssertEqual(v.normal,[0,0,1])
        XCTAssertEqual(try XCTUnwrap(source.refiningPatch(at: [1,0], maximumInsertions: 1,
            maximumLiftMetres: 0.00055, strength: 1)).mesh,next.mesh)
    }

    func testCreaseAndReindexedFlapStayFixedEvenWithSmoothEndpointNormals() throws {
        var rightAngle = points
        rightAngle[3] = [0,0,-0.01]
        let crease = try patch(rightAngle,split,normals: [[-0.25,-0.7,0.7],[0.25,-0.7,0.7]])
        let flap = try patch(points+[points[0],points[1],rightAngle[3]],split+[4,5,6],normals: curved)
        for surface in [crease,flap] {
            XCTAssertNil(surface.refiningPatch(at: [0,1],maximumInsertions: 1,
                                                maximumLiftMetres: 0.00055,strength: 1))
        }
    }

    func testRepresentableMidpointStaysWithinTheDeclaredLift() throws {
        for (z,cap): (Float,Float) in [(1.5,0.00055),(512,0.0001),(-512,0.0001)] {
            let input = try patch(points.map { $0 + Point(0,0,z) },split,normals: curved)
            let fit = try XCTUnwrap(input.refiningPatch(at: [0,1],maximumInsertions: 1,
                                                         maximumLiftMetres: cap,strength: 1))
            let lift = Double(fit.mesh.vertices[4].position.z) - Double(z)
            XCTAssertGreaterThan(lift,0)
            XCTAssertLessThanOrEqual(lift,Double(cap))
        }
    }

    func testPartialAndCompleteSplitsHaveConsistentOrientationAndNoTJunctions() throws {
        // The middle triangle can see one, two or three split edges.
        // Rotate its indices to exercise every case.
        let points: [Point] = [[0,0,0],[1,0,0],[0,1,0],[1,1,0],[0,-1,0],[-1,0,0]]
        for i in 0..<3 {
            let face = (0..<3).map { UInt16(($0+i)%3) }
            for count in 1...3 {
                let neighbors: [UInt16] = [1,0,4, 2,1,3, 0,2,5]
                let source = try patch(points,face+neighbors.prefix(3*count))
                let actual = try XCTUnwrap(source.refiningPatch(at: [0,1,2],maximumInsertions: count,
                                                                 maximumLiftMetres: 0,strength: 0)).mesh
                XCTAssertEqual(actual.vertices.count,points.count+count)
                XCTAssertEqual(actual.indices.count,3*(1+3*count))
                var edges = [Int:Int]()
                var total: Float = 0
                for j in stride(from: 0,to: actual.indices.count,by: 3) {
                    let ids = actual.indices[j..<(j+3)].map { Int($0) }
                    let v = ids.map { actual.vertices[$0].position }
                    let z = simd_cross(v[1]-v[0],v[2]-v[0]).z
                    XCTAssertGreaterThan(z,0)
                    total += z
                    for k in 0..<3 {
                        let a = ids[k], b = ids[(k+1)%3]
                        edges[min(a,b)*100+max(a,b),default: 0] += 1
                    }
                }
                XCTAssertEqual(total,Float(1+count))
                XCTAssertEqual(edges.values.filter { $0 == 1 }.count,3+count)
                XCTAssertTrue(edges.values.allSatisfy { $0 <= 2 })
                XCTAssertNil(source.refiningPatch(at: [0,1,2],maximumInsertions: count-1,
                                                    maximumLiftMetres: 0,strength: 1))
            }
        }
    }

    func testRejectsFoldsSeamsAndInvalidBudgetsWithoutChangingTheSource() throws {
        for m in try [patch(points,split,mixed: true),
                      patch(points,split,normals: [[0,0,-1]]),
                      patch(points,split+[0,1,3]),patch(points,[0,1,2,0,1,3])] {
            XCTAssertNil(m.refiningPatch(at: [0,1],maximumInsertions: 1,maximumLiftMetres: 0,strength: 0))
        }
        var thin = points
        thin[2].y = 0.0001
        let surface = try patch(thin,split,normals: [[-0.25,1,0],[0.25,1,0]])
        func apply(_ indices: Set<Int>, _ n: Int, _ lift: Float, _ amount: Float) -> SkinBinding? {
            surface.refiningPatch(at: indices,maximumInsertions: n,maximumLiftMetres: lift,
                                   strength: amount,trianglePolicy: .fineDetail)
        }
        XCTAssertNil(apply([0,1],1,0.002,1))
        XCTAssertNil(apply([0,1],257,0,0))
        XCTAssertNil(apply([0,1,999],1,0,0))
        XCTAssertNil(apply([0,2],1,0,0))
        XCTAssertNil(apply([0,1],1,0.003,0))
        XCTAssertNil(apply([0,1],1,.nan,0))
        XCTAssertNil(apply([0,1],1,0,.infinity))
        XCTAssertNil(surface.refiningPatch(at: [0,1],maximumInsertions: 1,maximumLiftMetres: 0,strength: 0))
        XCTAssertNotNil(apply([0,1],1,0,0))
        XCTAssertEqual(surface.mesh.indices,split)
    }
}
