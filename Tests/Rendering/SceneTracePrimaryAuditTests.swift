import AegisCore
@testable import AegisMetal
import simd
import XCTest

final class SceneTracePrimaryAuditTests: XCTestCase {
    private func fixture(_ depths: [Double], offsets: [SIMD2<Double>]? = nil,
                         glazing: Bool = false, reverseInput: Bool = false) throws -> (SceneTracePrimaryAudit, SceneRenderView) {
        let id = SceneRenderIdentifier(rawValue: 1)!
        let vertices: [SceneMesh.Vertex] = [
            .init(position: [-2,-2,0], normal: [0,0,1]),
            .init(position: [2,-2,0], normal: [0,0,1]),
            .init(position: [0,2,0], normal: [0,0,1])
        ]
        let mesh = try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0,1,2], linearColor: [1,1,1]))
        let origin = WorldPosition(meters: .zero)!
        let camera = SceneCameraPose(position: origin, orientation: .identity)
        let projection = ScenePerspectiveProjection(verticalFieldOfViewRadians: 1, aspectRatio: 1,
                                                    nearPlaneMeters: 0.1, farPlaneMeters: 10)!
        let view = SceneRenderView(identifier: id, previousCameraPose: camera, currentCameraPose: camera,
            projection: projection, worldOrigin: origin, maximumAxisOffsetMeters: 20)!
        let ordered = depths.enumerated().map { index, z in
            let offset = offsets?[index] ?? .zero
            let pose = SceneRenderPose(position: WorldPosition(meters: [offset.x,offset.y,z])!, orientation: .identity)!
            let name = SceneRenderIdentifier(rawValue: UInt64(index + 1))!
            return SceneRenderInstance(identifier: name, entityIdentifier: name, meshIdentifier: id,
                                       previousPose: pose, currentPose: pose)
        }
        let instances = reverseInput ? Array(ordered.reversed()) : ordered
        let budget = SceneRenderSnapshotBudget(maximumViews: 1, maximumInstances: 4, maximumLogicalBytes: 65536)!
        let snapshot = try XCTUnwrap(RenderSceneSnapshot(frameIdentifier: 1, interpolationAlpha: 1,
            views: [view], instances: instances, budget: budget))
        var input = SceneRenderMesh(identifier: id, mesh: mesh)
        if glazing { input.surface = .glazing(absorption: 0.1) }
        return (try SceneTracePrimaryAudit(meshes: [input],
                                           snapshot: snapshot, view: view), view)
    }

    func testUniqueNearestDepthIdentityAndRecovery() throws {
        let (oracle, _) = try fixture([-2, -3])
        XCTAssertEqual(oracle.triangleCount, 2)
        guard case .hit(let hit) = try oracle.nearest(origin: .zero, direction: [0,0,-1], near: 0.1, far: 10)
        else { return XCTFail("expected unique hit") }
        XCTAssertEqual(hit.ordinal, 1)
        XCTAssertEqual(hit.distance, 2, accuracy: 1e-10)
        let depth = Float(10.0 / 9.9 * (1 - 0.1 / 2))
        let guide = SIMD4<Float>(0,0,-2,1)
        func matches(_ g: SIMD4<Float>, _ d: Float) -> Bool {
            SceneTracePrimaryAudit.corresponds(hit, guide: g, rasterDepth: d, eye: .zero,
                                               forward: [0,0,-1], near: 0.1, far: 10)
        }
        XCTAssertTrue(matches(guide, depth))
        XCTAssertFalse(matches([0,0,-2,2], depth))
        XCTAssertFalse(matches([0,0,-2.02,1], depth))
        XCTAssertFalse(matches(guide, depth + 0.001))
        XCTAssertFalse(matches(guide, .nan))
        guard case .hit(let next) = try oracle.nearest(origin: .zero, direction: [0,0,-1], near: 0.1,
                                                       far: 10, excludingOrdinal: 1) else {
            return XCTFail("expected farther hit")
        }
        XCTAssertEqual(next.ordinal, 2)
        XCTAssertEqual(try oracle.nearest(origin: [0,0,-2], direction: [0,0,-1], near: 0.002,
                                           far: 0.99, excludingOrdinal: 1), .miss)
        XCTAssertEqual(try oracle.nearest(origin: [0,0,-2], direction: [0,0,-1], near: 0.002,
                                           far: 0.999, excludingOrdinal: 1), .ambiguous)
        XCTAssertEqual(try oracle.nearest(origin: [0,0,-2], direction: [0,0,-1], near: 1.001,
                                           far: 2, excludingOrdinal: 1), .ambiguous)
        guard case .hit = try oracle.nearest(origin: [0,0,-2], direction: [0,0,-1], near: 0.002,
                                              far: 1.998, excludingOrdinal: 1) else {
            return XCTFail("expected segment blocker")
        }
        XCTAssertThrowsError(try oracle.nearest(origin: .zero, direction: .zero, near: 0.1, far: 10))
        XCTAssertThrowsError(try oracle.nearest(origin: .zero, direction: [0,0,-1], near: 1, far: 1))
        XCTAssertEqual(try oracle.nearest(origin: .zero, direction: [0,0,-1], near: 0.1, far: 10), .hit(hit))
    }

    func testRejectsDegenerateAndTransparentInputs() throws {
        let degenerate: [SceneMesh.Vertex] = [
            .init(position: [-2,-2,0], normal: [0,0,1]),
            .init(position: [2,-2,0], normal: [0,0,1]),
            .init(position: [0,-2,0], normal: [0,0,1])
        ]
        XCTAssertNil(SceneMesh(vertices: degenerate, indices: [0,1,2], linearColor: [1,1,1]))
        XCTAssertThrowsError(try fixture([-2], glazing: true)) {
            XCTAssertEqual($0 as? SceneSnapshotRendererError, .invalidView)
        }
        XCTAssertNoThrow(try fixture([-2]))
    }

    func testEdgesAndCoincidentSurfacesAreAmbiguous() throws {
        let (one, _) = try fixture([-2])
        XCTAssertEqual(try one.nearest(origin: .zero, direction: [2,-2,-2], near: 0.1, far: 10), .ambiguous)
        XCTAssertEqual(try one.nearest(origin: .zero, direction: [2.000001,-2,-2], near: 0.1, far: 10), .ambiguous)
        XCTAssertEqual(try one.nearest(origin: .zero, direction: [0,0,-1], near: 0.1, far: 1.9999), .ambiguous)
        XCTAssertEqual(try one.nearest(origin: .zero, direction: [5,0,-2], near: 0.1, far: 10), .miss)
        let (overlap, _) = try fixture([-2, -2])
        XCTAssertEqual(try overlap.nearest(origin: .zero, direction: [0,0,-1], near: 0.1, far: 10), .ambiguous)
        let (edgeBeforeHit, _) = try fixture([-2, -3], offsets: [[0,2.001], [0,0]])
        XCTAssertEqual(try edgeBeforeHit.nearest(origin: .zero, direction: [0,0,-1], near: 0.1, far: 10), .ambiguous)
    }

    func testDepthToleranceCannotHideASecondSurface() throws {
        let (oracle, _) = try fixture([-6, -6.004])
        guard case .hit(let hit) = try oracle.nearest(origin: .zero, direction: [0,0,-1], near: 0.07, far: 120)
        else { return XCTFail("expected unique CPU hit") }
        let fartherDepth = Float(120.0 / (120.0 - 0.07) * (1 - 0.07 / 6.004))
        let nearDepth = Float(120.0 / (120.0 - 0.07) * (1 - 0.07 / 6))
        XCTAssertFalse(SceneTracePrimaryAudit.corresponds(hit, guide: [0,0,-6,1], rasterDepth: fartherDepth,
            eye: .zero, forward: [0,0,-1], near: 0.07, far: 120))
        XCTAssertFalse(SceneTracePrimaryAudit.corresponds(hit, guide: [0,0,-6,1], rasterDepth: nearDepth,
            eye: .zero, forward: [0,0,-1], near: 0.07, far: 120))
    }

    func testClearDepthCannotMatchNearFarPlane() throws {
        let (oracle, _) = try fixture([-9.995])
        guard case .hit(let hit) = try oracle.nearest(origin: .zero, direction: [0,0,-1], near: 0.1, far: 10)
        else { return XCTFail("expected CPU hit") }
        XCTAssertFalse(SceneTracePrimaryAudit.corresponds(hit, guide: [0,0,-9.995,1], rasterDepth: 1,
            eye: .zero, forward: [0,0,-1], near: 0.1, far: 10))
    }

    func testInstanceOrderAndTriangleBudget() throws {
        let (reversed, _) = try fixture([-2, -3], reverseInput: true)
        guard case .hit(let first) = try reversed.nearest(origin: .zero, direction: [0,0,-1], near: 0.1, far: 10)
        else { return XCTFail("expected ordered hit") }
        XCTAssertEqual(first.ordinal, 1)

        let id = SceneRenderIdentifier(rawValue: 1)!
        let vertices: [SceneMesh.Vertex] = [
            .init(position: [-2,-2,0], normal: [0,0,1]),
            .init(position: [2,-2,0], normal: [0,0,1]),
            .init(position: [0,2,0], normal: [0,0,1])
        ]
        let indices = Array(repeating: [0,1,2] as [UInt16], count: 4096).flatMap { $0 }
        let mesh = try XCTUnwrap(SceneMesh(vertices: vertices, indices: indices, linearColor: [1,1,1]))
        let origin = WorldPosition(meters: .zero)!
        let camera = SceneCameraPose(position: origin, orientation: .identity)
        let projection = ScenePerspectiveProjection(verticalFieldOfViewRadians: 1, aspectRatio: 1,
                                                    nearPlaneMeters: 0.1, farPlaneMeters: 20)!
        let view = SceneRenderView(identifier: id, previousCameraPose: camera, currentCameraPose: camera,
            projection: projection, worldOrigin: origin, maximumAxisOffsetMeters: 20)!
        let budget = SceneRenderSnapshotBudget(maximumViews: 1, maximumInstances: 9, maximumLogicalBytes: 65536)!
        func scene(_ count: Int) throws -> RenderSceneSnapshot {
            let instances = (0..<count).map { i in
                let name = SceneRenderIdentifier(rawValue: UInt64(i+1))!
                let pose = SceneRenderPose(position: WorldPosition(meters: [0,0,Double(-i-2)])!, orientation: .identity)!
                return SceneRenderInstance(identifier: name, entityIdentifier: name, meshIdentifier: id,
                                           previousPose: pose, currentPose: pose)
            }
            return try XCTUnwrap(RenderSceneSnapshot(frameIdentifier: 1, interpolationAlpha: 1,
                views: [view], instances: instances, budget: budget))
        }
        let input = SceneRenderMesh(identifier: id, mesh: mesh)
        XCTAssertEqual(try SceneTracePrimaryAudit(meshes: [input], snapshot: scene(8), view: view).triangleCount, 32_768)
        XCTAssertThrowsError(try SceneTracePrimaryAudit(meshes: [input], snapshot: scene(9), view: view)) {
            XCTAssertEqual($0 as? SceneSnapshotRendererError, .invalidBudget)
        }
        XCTAssertNoThrow(try SceneTracePrimaryAudit(meshes: [input], snapshot: scene(1), view: view))
    }
}
