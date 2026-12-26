import AegisCore
import simd
import XCTest

final class FiberLockTests: XCTestCase {
    private let pigment = SceneMesh.Material(handle: .init(rawValue: 9), linearColor: [0.2, 0.1, 0.08])!
    private func row(_ z: Float, _ radius: Float = 0.004, x: Float = 0) -> FiberLock.Station {
        FiberLock.Station(center: [x, 0, z], radius: radius)!
    }

    func testTaperedCylinderMatchesAnalyticNormalsArcLengthAndWinding() throws {
        let path = [row(0, 0.008), row(0.01, 0.007), row(0.04, 0.004)]
        let lock = try XCTUnwrap(FiberLock(stations: path, rootNormal: [1, 0, 0], sides: 8, material: pigment))
        XCTAssertEqual(lock.count, 3)
        XCTAssertEqual(lock.lengthMetres, 0.04, accuracy: 1e-7)
        let vertices = lock.mesh.vertices, indices = lock.mesh.indices
        XCTAssertEqual(vertices.count, 27)
        XCTAssertEqual(indices.count, 96)
        XCTAssertEqual(lock.mesh.materials, [pigment])
        for i in path.indices {
            let a = vertices[i * 9], b = vertices[i * 9 + 8]
            XCTAssertEqual(a.position, b.position)
            XCTAssertEqual(a.normal, b.normal)
            XCTAssertEqual(a.uv.x, 0)
            XCTAssertEqual(b.uv.x, 1)
            XCTAssertEqual(a.uv.y, path[i].center.z / 0.04, accuracy: 1e-6)
            XCTAssertLessThan(simd_distance(a.normal, simd_normalize([1, 0, 0.1])), 1e-5)
            XCTAssertNil(a.tangent)
        }
        for i in stride(from: 0, to: indices.count, by: 3) {
            let a = vertices[Int(indices[i])], b = vertices[Int(indices[i + 1])], c = vertices[Int(indices[i + 2])]
            let normal = simd_normalize(simd_cross(b.position - a.position, c.position - a.position))
            for corner in [a, b, c] { XCTAssertGreaterThan(simd_dot(normal, corner.normal), 0.92) }
        }
    }

    func testInflectionKeepsTheSeamAndFrameOnTheSameSide() throws {
        let path = [row(0), row(0.02, x: 0.005), row(0.04), row(0.06, x: -0.005), row(0.08)]
        let map = try XCTUnwrap(SceneMesh.LinearTexture(width: 1, height: 1, rgba: [128, 128, 255, 255]))
        let material = try XCTUnwrap(SceneMesh.Material(handle: pigment.handle, linearColor: .one,
                                                       metallicRoughness: .init(metallic: 0, roughness: 1),
                                                       normalMap: map))
        let lock = try XCTUnwrap(FiberLock(stations: path, rootNormal: [0, 1, 0], sides: 6, material: material))
        for i in path.indices {
            let a = lock.mesh.vertices[i * 7], b = lock.mesh.vertices[i * 7 + 6]
            XCTAssertEqual(a.position, path[i].center + [0, path[i].radius, 0])
            let tangent = try XCTUnwrap(a.tangent)
            XCTAssertLessThan(tangent.x, -0.95)
            XCTAssertEqual(tangent, b.tangent)
            XCTAssertEqual(tangent.w, 1)
        }
    }

    func testCardAttachesToPolygonAndSkinRowsIncludeBothSeamVertices() throws {
        let path = [row(0), row(0.013), row(0.03)]
        let lock = try XCTUnwrap(FiberLock(stations: path, rootNormal: [1, 0, 0], sides: 8, material: pigment))
        let samples = try path.indices.map { try XCTUnwrap(lock.surface(at: $0, around: 0.0625)) }
        let card = try XCTUnwrap(FiberCard(stations: samples, rootWidth: 0.0002, lift: 0.0005, taper: 0.4))
        let root = try XCTUnwrap(card.vertex(at: 0, across: 0.5))
        XCTAssertEqual(root.position, (lock.mesh.vertices[0].position + lock.mesh.vertices[1].position) * 0.5)
        XCTAssertLessThan(simd_length(root.position), path[0].radius)
        XCTAssertEqual(lock.surface(at: 1, around: 0)?.center, lock.surface(at: 1, around: 1)?.center)
        XCTAssertNil(lock.surface(at: -1, around: 0))
        XCTAssertNil(lock.surface(at: Int.max, around: 0))
        for u: Float in [-0.01, 1.01, .nan, .infinity] { XCTAssertNil(lock.surface(at: 0, around: u)) }

        let joints = (0...1).map { Skeleton.Joint(id: UInt32($0), parentIndex: $0 == 0 ? nil : 0, restLocal: .init()!) }
        let rig = try XCTUnwrap(Skeleton(id: 3, joints: joints, maximumJoints: 2))
        let a = SkinBinding.Influences(jointIndices: .zero, weights: [1, 0, 0, 0])!
        let b = SkinBinding.Influences(jointIndices: [1, 0, 0, 0], weights: [0.5, 0.5, 0, 0])!
        let bad = SkinBinding.Influences(jointIndices: [2, 0, 0, 0], weights: [1, 0, 0, 0])!
        XCTAssertNil(lock.bound(to: rig, influences: [a, b]))
        XCTAssertNil(lock.bound(to: rig, influences: [a, bad, a]))
        let binding = try XCTUnwrap(lock.bound(to: rig, influences: [a, b, a]))
        XCTAssertEqual(binding.mesh, lock.mesh)
        for (i, weight) in binding.influences.enumerated() { XCTAssertEqual(weight, i / 9 == 1 ? b : a) }
    }

    func testRejectsUnusableStationsFramesAndInsideFoldsBeforeRetry() {
        for radius: Float in [.nan, .infinity, -1, 0.000099, 0.0301] {
            XCTAssertNil(FiberLock.Station(center: .zero, radius: radius))
        }
        for x: Float in [.nan, .infinity, -10.01, 10.01] {
            XCTAssertNil(FiberLock.Station(center: [x, 0, 0], radius: 0.005))
        }
        func sweep(_ path: [FiberLock.Station], _ root: SIMD3<Float> = [1, 0, 0]) -> FiberLock? {
            FiberLock(stations: path, rootNormal: root, sides: 8, material: pigment, trianglePolicy: .fineDetail)
        }
        let path = [row(0), row(0.01)]
        for root: SIMD3<Float> in [.zero, [0, 0, 1], [0.0001, 0, -1], [0, .nan, 0], [2, 0, 0]] {
            XCTAssertNil(sweep(path, root))
        }
        XCTAssertNil(sweep([]))
        XCTAssertNil(sweep([row(0)]))
        for end in [row(0), row(0.000049), row(0.081)] { XCTAssertNil(sweep([row(0), end])) }
        XCTAssertNil(sweep(path + [row(0)]))
        XCTAssertNil(sweep(path + [row(0.01, x: 0.02)]))
        XCTAssertNil(sweep([row(0, 0.03), row(0.002, 0.03), row(0.003, 0.03, x: 0.002)]))
        XCTAssertNotNil(sweep(path))
    }

    func testStrongTaperMustNotHideAReversedInnerEdge() {
        // The seam recedes by 9.54 mm while the middle segment advances 5 mm.
        // Taper tilts the shading normals enough to mask the inverted strip.
        let path = [row(-0.014, 0.029, x: 0.014), row(0, 0.026),
                    row(0.005, 0.012), row(0.017, 0.001, x: 0.012)]
        // This edge advances along the segment but crosses the next ring plane.
        let crossing = [row(0, 0.029), row(0.002, 0.002), row(0.018, 0.001, x: 0.016)]
        for policy: SceneMesh.TrianglePolicy in [.standard, .fineDetail] {
            XCTAssertNil(FiberLock(stations: crossing, rootNormal: [1, 0, 0], sides: 8,
                                   material: pigment, trianglePolicy: policy))
            XCTAssertNil(FiberLock(stations: path, rootNormal: [1, 0, 0], sides: 8,
                                   material: pigment, trianglePolicy: policy))
        }
    }

    func testEnforcesMeshBudgetsAndRequiresExplicitSmallTrianglePolicy() throws {
        func sweep(_ n: Int, _ sides: Int) -> FiberLock? {
            FiberLock(stations: (0..<n).map { row(Float($0) * 0.005, 0.01) },
                      rootNormal: [1, 0, 0], sides: sides, material: pigment)
        }
        for sides in [Int.min, 5, 25, Int.max] { XCTAssertNil(sweep(2, sides)) }
        XCTAssertNil(sweep(257, 6))
        XCTAssertNil(sweep(87, 24))
        XCTAssertNil(sweep(130, 16))
        XCTAssertEqual(try XCTUnwrap(sweep(129, 16)).mesh.indices.count, SceneMesh.indexLimit)
        XCTAssertEqual(try XCTUnwrap(sweep(256, 8)).count, 256)
        let small = [row(0, 0.0001), row(0.00005, 0.0001)]
        XCTAssertNil(FiberLock(stations: small, rootNormal: [1, 0, 0], sides: 24, material: pigment))
        XCTAssertNotNil(FiberLock(stations: small, rootNormal: [1, 0, 0], sides: 24,
                                  material: pigment, trianglePolicy: .fineDetail))
    }
}
