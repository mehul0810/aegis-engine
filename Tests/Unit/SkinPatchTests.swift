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

    private var chartPoints: [Point] {
        [points[0], points[1], points[2], points[1], points[0], points[3]]
    }

    private var chartNormals: [Point] {
        [curved[0],curved[1],[0,0,1],curved[1],curved[0],[0,0,1]]
    }

    private let charts: [UInt16] = [0,1,2,3,4,5]
    private let seam: Set<Int> = [0,1,3,4]

    func testCurvedSplitRetainsTwoUVSamplesAndOneGeometricEdge() throws {
        let skin = try patch(chartPoints, charts, normals: chartNormals)
        XCTAssertNil(skin.refiningPatch(at: seam, maximumInsertions: 2,
                                        maximumLiftMetres: 0.002, strength: 1))
        XCTAssertNil(skin.rounding(at: seam, maximumInsertions: 1,
                                   maximumLiftMetres: 0.002, strength: 1))
        let next = try XCTUnwrap(skin.rounding(at: seam, maximumInsertions: 2,
                                               maximumLiftMetres: 0.002, strength: 1))
        let vertices = next.mesh.vertices
        XCTAssertEqual(Array(vertices.prefix(6)), skin.mesh.vertices)
        XCTAssertEqual(vertices.count, 8)
        XCTAssertEqual(vertices[6].position, vertices[7].position)
        XCTAssertEqual(vertices[6].normal, vertices[7].normal)
        XCTAssertEqual(vertices[6].uv, [0.5,0.5])
        XCTAssertEqual(vertices[7].uv, [1,0.5])
        XCTAssertEqual(vertices[6].position.z, 0.00117647, accuracy: 1e-8)
        XCTAssertEqual(next.mesh.indices, [0,6,2,6,1,2,3,7,5,7,4,5])
        XCTAssertEqual(next.mesh.submeshes.map(\.indexRange), [0..<6,6..<12])
        XCTAssertEqual(next.mesh.submeshes.map(\.material), skin.mesh.submeshes.map(\.material))
        XCTAssertEqual(next.influences[6], next.influences[7])
        XCTAssertEqual(next.influences[6], skin.influences[0])
        let rotation = simd_quatf(angle: .pi / 3, axis: [0,1,0])
        let local = try XCTUnwrap(Skeleton.Transform(translation: [1,2,3], rotationXYZW: rotation.vector))
        let pose = try XCTUnwrap(next.skeleton.pose(localTransforms: [local,local]))
        let palette = try XCTUnwrap(next.palette(for: pose))
        func transformed(_ i: Int) -> SIMD4<Float> {
            palette[Int(next.influences[i].jointIndices.x)] * SIMD4(vertices[i].position,1)
        }
        XCTAssertEqual(transformed(6), transformed(7))
        XCTAssertEqual(try XCTUnwrap(skin.rounding(at: [4,3,1,0], maximumInsertions: 256,
                                                   maximumLiftMetres: 0.002, strength: 1)).mesh, next.mesh)
    }

    func testCurvesSkipHardIncompleteIncompatibleAndNonManifoldEdges() throws {
        let pair = try patch(chartPoints, charts, normals: chartNormals)
        let wrong = try patch(chartPoints, charts, normals: chartNormals, mixed: true)
        var splitNormals = chartNormals
        splitNormals[3].y = 0.1
        let sharp = try patch(chartPoints, charts, normals: splitNormals)
        let extra = try patch(chartPoints + [[0,-0.01,0.001]], charts + [1,0,6], normals: chartNormals)
        let reversed = try patch(chartPoints, [0,1,2,4,3,5], normals: chartNormals)
        var folded = chartPoints
        folded[5] = [0,0,-0.01]
        let crease = try patch(folded, charts, normals: chartNormals)
        for candidate in [wrong, sharp, extra, reversed, crease] {
            XCTAssertNil(candidate.rounding(at: seam, maximumInsertions: 2,
                                            maximumLiftMetres: 0.001, strength: 1))
        }
        for selection in [Set<Int>(), [0,1,3], [0,1,3,4,6]] {
            XCTAssertNil(pair.rounding(at: selection, maximumInsertions: 2,
                                       maximumLiftMetres: 0.001, strength: 1))
        }
        for budget in [0,257] {
            XCTAssertNil(pair.rounding(at: seam, maximumInsertions: budget,
                                       maximumLiftMetres: 0.001, strength: 1))
        }
        for invalid: Float in [-0.0001, 1.1, .infinity, .nan] {
            XCTAssertNil(pair.rounding(at: seam, maximumInsertions: 2,
                                       maximumLiftMetres: invalid, strength: 1))
            XCTAssertNil(pair.rounding(at: seam, maximumInsertions: 2,
                                       maximumLiftMetres: 0.001, strength: invalid))
        }
        let accepted = try XCTUnwrap(pair.rounding(at: seam, maximumInsertions: 2,
                                                   maximumLiftMetres: 0.0001, strength: 1))
        XCTAssertEqual(accepted.mesh.vertices[6].position.z, 0.0001, accuracy: 1e-8)
    }

    func testCurvatureOrderingAndCircularReference() throws {
        // A radius 25 mm cylinder, with two chord lengths across separate patches.
        let r: Float = 0.025
        let x = points.map { Point($0.x * 0.5, $0.y, $0.z) }
        let surface = x + points.map { $0 + Point(0,0.05,0) }
        let directions = (x + points).map { p in
            Point(p.x / r,0,sqrt(1 - (p.x/r)*(p.x/r)))
        }
        let skin = try patch(surface, split + split.map { $0 + 4 }, normals: directions)
        let first = try XCTUnwrap(skin.rounding(at: [0,1,4,5], maximumInsertions: 1,
                                                maximumLiftMetres: 0.002, strength: 1))
        let mid = first.mesh.vertices[8]
        XCTAssertEqual(mid.position.y, 0.05)
        let center = Point(0, 0.05, -sqrt(r*r-0.01*0.01))
        let flat = (surface[4]+surface[5])*0.5
        let radialDeficit = r - simd_distance(flat, center)
        XCTAssertLessThan(abs(r - simd_distance(mid.position, center)), radialDeficit * 0.25)
        let quarter = (surface[4]+mid.position)*0.5
        XCTAssertLessThan(abs(r - simd_distance(quarter,center)), radialDeficit * 0.5)
        let control = try XCTUnwrap(skin.rounding(at: [0,1,4,5], maximumInsertions: 1,
                                                  maximumLiftMetres: 0.002, strength: 0))
        XCTAssertEqual(control.mesh.vertices[8].position, flat)
        XCTAssertEqual(control.mesh.indices, first.mesh.indices)
        let both = try XCTUnwrap(skin.rounding(at: [0,1,4,5], maximumInsertions: 2,
                                               maximumLiftMetres: 0.002, strength: 1))
        XCTAssertEqual(both.mesh.vertices[8], mid)
        XCTAssertEqual(both.mesh.vertices[9].position.y, 0)
    }

    func testCurveLiftCannotAdmitAnOtherwiseInvalidParentTriangle() throws {
        var thin = points
        thin[2].y = 0.0001
        let source = try patch(thin, split, normals: curved)
        XCTAssertNil(SceneMesh(vertices: source.mesh.vertices, indices: split,
                               materials: source.mesh.materials, submeshes: source.mesh.submeshes))
        // Here both lifted children clear the standard area floor.
        // That alone must not let the caller omit the trusted opt-in.
        XCTAssertNil(source.rounding(at: [0,1], maximumInsertions: 1,
                                     maximumLiftMetres: 0.002, strength: 1))
        let trusted = try XCTUnwrap(source.rounding(at: [0,1], maximumInsertions: 1,
                                                    maximumLiftMetres: 0.002, strength: 1,
                                                    trianglePolicy: .fineDetail))
        XCTAssertNotNil(SceneMesh(vertices: trusted.mesh.vertices, indices: trusted.mesh.indices,
                                  materials: trusted.mesh.materials, submeshes: trusted.mesh.submeshes))
    }

    func testCurvesRespectBothMeshBudgetsAndDoNotPublishAFold() throws {
        let padded = chartPoints + Array(repeating: Point.zero, count: SceneMesh.vertexLimit - 7)
        let full = try patch(padded, charts, normals: chartNormals)
        XCTAssertNil(full.rounding(at: seam, maximumInsertions: 256,
                                   maximumLiftMetres: 0.002, strength: 1))
        let extra = chartPoints + points.map { $0 + Point(0,0.05,0) }
        func batched(_ triangles: Int) throws -> SkinBinding {
            let filler: [UInt16] = [6,7,8]
            let fill = Array(repeating: filler, count: triangles - 2).flatMap { $0 }
            return try patch(extra, charts + fill, normals: chartNormals)
        }
        let packed = try batched(SceneMesh.indexLimit / 3 - 1)
        XCTAssertNil(packed.rounding(at: seam, maximumInsertions: 2,
                                     maximumLiftMetres: 0.002, strength: 1))
        let exact = try batched(SceneMesh.indexLimit / 3 - 2)
        let fit = try XCTUnwrap(exact.rounding(at: seam, maximumInsertions: 2,
                                               maximumLiftMetres: 0.002, strength: 1))
        XCTAssertEqual(fit.mesh.indices.count, SceneMesh.indexLimit)
        var thin = points
        thin[2].y = 0.0001
        let narrow = try patch(thin, split, normals: [[-0.25,1,0],[0.25,1,0]])
        XCTAssertNil(narrow.rounding(at: [0,1], maximumInsertions: 1,
                                     maximumLiftMetres: 0.002, strength: 1, trianglePolicy: .fineDetail))
        XCTAssertNil(narrow.rounding(at: [0,1], maximumInsertions: 1,
                                     maximumLiftMetres: 0, strength: 0))
        XCTAssertNotNil(narrow.rounding(at: [0,1], maximumInsertions: 1,
                                        maximumLiftMetres: 0, strength: 0, trianglePolicy: .fineDetail))
        XCTAssertEqual(narrow.mesh.indices, split)
    }

    func testTwoPartsReserveTheJoinAtomicallyAcrossATextureSplit() throws {
        let a = try patch(points + chartPoints.map { $0 + [0.1,0.1,0] },
                          [0,1,2,4,5,6], normals: curved)
        let b = try patch(chartPoints, [3,4,5,1,2,0], normals: chartNormals)
        // A second copy of the same edge in b obscures a nonmanifold join.
        XCTAssertNil(SkinBinding.refiningCurves(in: [(a,[0,1]),(b,[3,4])], maximumInsertionsPerPart: 1,
                                                 maximumLiftMetres: 0.001, strength: 1))
        let unique = try patch(chartPoints + points.map { $0 + [0.1,-0.1,0] },
                               [3,4,5,6,7,8], normals: chartNormals)
        let result = try XCTUnwrap(SkinBinding.refiningCurves(in: [(a,[0,1]),(unique,[3,4])],
            maximumInsertionsPerPart: 1, maximumLiftMetres: 0.001, strength: 1))
        let u = try XCTUnwrap(result.first?.mesh.vertices.last)
        let v = try XCTUnwrap(result.last?.mesh.vertices.last)
        XCTAssertEqual(u.position, v.position)
        XCTAssertEqual(u.normal, v.normal)
        XCTAssertNotEqual(u.uv, v.uv)
        XCTAssertEqual(u.position.z, 0.001, accuracy: 1e-8)
        XCTAssertEqual(result[0].mesh.indices.count,9)
        XCTAssertEqual(result[1].mesh.indices.count,9)
        XCTAssertNil(SkinBinding.refiningCurves(in: [(a,[0,1]),(unique,[3])], maximumInsertionsPerPart: 1,
                                                 maximumLiftMetres: 0.001, strength: 1))
        let full = try patch(chartPoints + points.map { $0 + [0.1,-0.1,0] } +
                             Array(repeating: Point.zero, count: SceneMesh.vertexLimit - 10),
                             [3,4,5,6,7,8], normals: chartNormals)
        XCTAssertNil(SkinBinding.refiningCurves(in: [(a,[0,1]),(full,[3,4])], maximumInsertionsPerPart: 2,
                                                 maximumLiftMetres: 0.001, strength: 1))
        for count in [0,5] {
            XCTAssertNil(SkinBinding.refiningCurves(in: Array(repeating: (a,[0,1]), count: count),
                maximumInsertionsPerPart: 2, maximumLiftMetres: 0.001, strength: 1))
        }
    }

    func testCurveAdmissionIncludesWholeRigAndAllInputParts() throws {
        let source = try patch(points, split, normals: curved)
        func replaceRig(_ id: UInt64, _ joints: [Skeleton.Joint], on skin: SkinBinding) throws -> SkinBinding {
            let rig = try XCTUnwrap(Skeleton(id: id, joints: joints, maximumJoints: 257))
            return try XCTUnwrap(SkinBinding(skeleton: rig, mesh: skin.mesh, influences: skin.influences))
        }
        func fit(_ other: SkinBinding) -> [SkinBinding]? {
            SkinBinding.refiningCurves(in: [(source,[0,1]),(other,[])],
                maximumInsertionsPerPart: 1, maximumLiftMetres: 0.001, strength: 1)
        }
        let remote = try patch(points.map { $0 + [1,0,0] }, split)
        let accepted = try XCTUnwrap(fit(remote))
        XCTAssertEqual(accepted[0].mesh.vertices.count, 5)
        XCTAssertEqual(accepted[1].mesh, remote.mesh)
        let tangentVertices = remote.mesh.vertices.map {
            SceneMesh.Vertex(position: $0.position, normal: $0.normal, uv: $0.uv, tangent: [1,0,0,1])
        }
        let tangentMesh = try XCTUnwrap(SceneMesh(vertices: tangentVertices, indices: split,
            materials: remote.mesh.materials, submeshes: remote.mesh.submeshes))
        let tangentSkin = try XCTUnwrap(SkinBinding(skeleton: remote.skeleton, mesh: tangentMesh,
                                                    influences: remote.influences))
        XCTAssertNil(fit(tangentSkin))
        XCTAssertNil(try fit(replaceRig(10, source.skeleton.joints, on: remote)))
        let changed = Skeleton.Joint(id: 3, parentIndex: 0, restLocal: .init()!)
        XCTAssertNil(try fit(replaceRig(9, [source.skeleton.joints[0],changed], on: remote)))
        let wide = (0...256).map { i in
            Skeleton.Joint(id: UInt32(i + 1), parentIndex: i > 0 ? 0 : nil, restLocal: .init()!)
        }
        let large = try replaceRig(9, wide, on: source)
        XCTAssertNil(large.rounding(at: [0,1], maximumInsertions: 1, maximumLiftMetres: 0.001, strength: 1))
        let exact = try replaceRig(9, Array(wide.dropLast()), on: source)
        XCTAssertNotNil(exact.rounding(at: [0,1], maximumInsertions: 1, maximumLiftMetres: 0.001, strength: 1))
    }

    func testCurvesResolveEqualPriorityByOriginalEdgeOrder() throws {
        let p = points + points.map { $0 + [0,0.05,0] }
        let frames = curved + [[0,0,1],[0,0,1]] + curved
        let input = try patch(p, split + split.map { $0 + 4 }, normals: frames)
        let reverse = try patch(p, split.map { $0 + 4 } + split, normals: frames)
        for (original, y) in [(input, Float(0)), (reverse, Float(0.05))] {
            let best = try XCTUnwrap(original.rounding(at: [0,1,4,5], maximumInsertions: 1,
                                                       maximumLiftMetres: 0.001, strength: 1))
            XCTAssertEqual(best.mesh.vertices[8].position.y, y)
            let again = try XCTUnwrap(original.rounding(at: [5,1,4,0], maximumInsertions: 1,
                                                        maximumLiftMetres: 0.001, strength: 1))
            XCTAssertEqual(best.mesh, again.mesh)
        }
    }
}


private extension SkinBinding {
    func rounding(at selected: Set<Int>, maximumInsertions: Int,
                  maximumLiftMetres: Float, strength: Float,
                  trianglePolicy: SceneMesh.TrianglePolicy = .standard) -> SkinBinding? {
        Self.refiningCurves(in: [(self, selected)], maximumInsertionsPerPart: maximumInsertions,
                            maximumLiftMetres: maximumLiftMetres, strength: strength,
                            trianglePolicy: trianglePolicy)?.first
    }
}
