import AegisCore
@testable import AegisMetal
import simd
import XCTest

final class SceneTraceGeometryTests: XCTestCase {
    private func id(_ value: UInt64) -> SceneRenderIdentifier { .init(rawValue: value)! }

    private func make(_ names: [UInt64], duplicate: Bool = false, copies: Int = 1,
                      offset: Double = 0, extended: Bool = false) throws -> SceneTraceGeometry {
        let origin = WorldPosition(meters: [1e10,0,0])!
        let camera = SceneCameraPose(position: origin, orientation: .identity)
        let projection = ScenePerspectiveProjection(verticalFieldOfViewRadians: 1, aspectRatio: 1,
                                                    nearPlaneMeters: 0.1, farPlaneMeters: 100)!
        let view = SceneRenderView(identifier: id(1), previousCameraPose: camera, currentCameraPose: camera,
                                   projection: projection, worldOrigin: origin, maximumAxisOffsetMeters: 100,
                                   visibilityMask: 1)!
        let normal = simd_normalize(SIMD3<Float>(1,1,0))
        let vertices: [SceneMesh.Vertex] = [
            .init(position: .zero, normal: normal),
            .init(position: [1,0,0], normal: normal, uv: [1,0]),
            .init(position: [0,1,0], normal: normal, uv: [0,1])
        ]
        let base = SceneMesh.BaseColor(width: 1, height: 1, rgba: [17,19,23,255])!
        let map = SceneMesh.LinearTexture(width: 1, height: 1, rgba: [3,5,7,11])!
        let material = SceneMesh.Material(handle: .init(rawValue: 17), linearColor: [1,0,0], baseColor: base,
            metallicRoughness: .init(metallic: 0.25, roughness: 0.75), metallicRoughnessMap: map)!
        let indices = Array(repeating: [0,1,2] as [UInt16], count: copies).flatMap { $0 }
        let mesh = SceneMesh(vertices: vertices, indices: indices, materials: [material],
            submeshes: [.init(indexRange: 0..<indices.count, material: material.handle)!])!
        let input = SceneRenderMesh(identifier: id(7), mesh: mesh)
        let instances = names.map { name -> SceneRenderInstance in
            let x = name == 1 ? 10.0 : -10.0
            func pose(_ t: Double) -> SceneRenderPose {
                SceneRenderPose(position: origin.offset(by: [offset+x+t,0,-3])!,
                                orientation: .identity, scale: [2,1,1])!
            }
            return .init(identifier: id(name), entityIdentifier: id(name), meshIdentifier: id(7),
                         previousPose: pose(0), currentPose: pose(2), visibilityMask: name == 3 ? 2 : 1)
        }
        let budget = SceneRenderSnapshotBudget(maximumViews: 1, maximumInstances: 65, maximumLogicalBytes: 65536)!
        let snapshot = try XCTUnwrap(RenderSceneSnapshot(frameIdentifier: 1, interpolationAlpha: 0.5,
            views: [view], instances: instances, budget: budget))
        return try SceneTraceGeometry(meshes: duplicate ? [input,input] : [input], snapshot: snapshot, view: view,
                                      extendedGeometry: extended)
    }

    func testTraversalEscapesAndStableViewLocalIdentity() throws {
        let geometry = try make([2,3,1])
        let reverse = try make([1,2])
        XCTAssertEqual(geometry.nodes, reverse.nodes)
        XCTAssertEqual(geometry.triangles, reverse.triangles)
        XCTAssertEqual(geometry.nodes, [
            [-9,0,-3,3], [13,1,-3,-1],
            [-9,0,-3,2], [-7,1,-3,1],
            [11,0,-3,3], [13,1,-3,0]
        ])
        XCTAssertEqual(geometry.triangles.count, 16)
        XCTAssertEqual(geometry.triangles[1], [13,0,-3,1])
        XCTAssertEqual(geometry.triangles[9], [-7,0,-3,2])
        XCTAssertEqual(geometry.triangles[3].y, 2 * geometry.triangles[3].x, accuracy: 0.00001)
        XCTAssertEqual(geometry.triangles[6], [0,0,1,0])
        XCTAssertEqual(geometry.triangles[7], [0,1,0,0])
        XCTAssertEqual(geometry.materials, [[1,0,0,0.25],[0,0,0,0.75],[0,1,1,0],[1,1,1,0]])
        XCTAssertEqual(geometry.texels, [17,19,23,255,3,5,7,11])
    }

    func testExtendedTreeEscapesAndOrdinalsAtCapacity() throws {
        let names: [UInt64] = [1,2,4,5,6,7,8,9]
        let geometry = try make(names, copies: 4096, extended: true)
        XCTAssertEqual(geometry.nodes.count, 43_691 * 2)
        XCTAssertEqual(geometry.triangles.count, 32_768 * 8)
        XCTAssertEqual(geometry.triangles[32_767 * 8 + 1].w, 32_768)
        var index = 0
        var seen = Set<Int>()
        func walk(_ depth: Int) throws {
            guard depth <= 15, index < 43_691 else { throw SceneSnapshotRendererError.invalidBudget }
            let end = Int(geometry.nodes[2 * index].w)
            let leaf = Int(geometry.nodes[2 * index + 1].w)
            index += 1
            if leaf < 0 {
                var children = 0
                while index < end {
                    try walk(depth + 1)
                    children += 1
                }
                XCTAssertTrue((2...4).contains(children))
            } else {
                seen.insert(leaf)
            }
            XCTAssertEqual(index, end)
        }
        try walk(1)
        XCTAssertEqual(index, 43_691)
        XCTAssertEqual(seen, Set(0..<32_768))
    }

    func testInvalidGeometryDoesNotPreventSubsequentValidBuild() throws {
        XCTAssertThrowsError(try make([3]))
        XCTAssertThrowsError(try make([1], duplicate: true))
        XCTAssertThrowsError(try make([1], offset: 88))
        XCTAssertThrowsError(try make(Array(1...65)))
        XCTAssertThrowsError(try make([1,2,4,5,6], copies: 4096)) {
            XCTAssertEqual($0 as? SceneSnapshotRendererError, .invalidBudget)
        }
        XCTAssertEqual(try make([1]).nodes.count, 2)
    }
}
