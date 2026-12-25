import AegisCore
@testable import AegisMetal
import simd
import XCTest

final class SceneTileLightPlanTests: XCTestCase {
    private let id = SceneRenderIdentifier(rawValue: 1)!
    private func world(_ x: Double, _ y: Double, _ z: Double) throws -> WorldPosition {
        try XCTUnwrap(WorldPosition(meters: [x, y, z]))
    }

    private func light(_ number: UInt64, _ x: Double, _ y: Double, _ z: Double,
                       range: Float, color: SIMD3<Float>, mask: UInt64 = .max,
                       cone: SceneSpotCone? = nil) throws -> SceneLocalLight {
        try XCTUnwrap(SceneLocalLight(identifier: XCTUnwrap(SceneRenderIdentifier(rawValue: number)),
            position: world(x, y, z), linearColor: color, intensity: 2, rangeMeters: range,
            visibilityMask: mask, spotCone: cone))
    }

    private func snapshot(_ lights: [SceneLocalLight]) throws -> RenderSceneSnapshot {
        let origin = try world(0, 0, 0)
        let orientation = try XCTUnwrap(SceneRenderOrientation(xyzw: [0, 0, 0, 1]))
        let pose = SceneCameraPose(position: origin, orientation: orientation)
        let projection = try XCTUnwrap(ScenePerspectiveProjection(verticalFieldOfViewRadians: .pi / 2,
            aspectRatio: 1, nearPlaneMeters: 0.1, farPlaneMeters: 100))
        let view = try XCTUnwrap(SceneRenderView(identifier: id, previousCameraPose: pose,
            currentCameraPose: pose, projection: projection, worldOrigin: origin, maximumAxisOffsetMeters: 200))
        let budget = try XCTUnwrap(SceneRenderSnapshotBudget(maximumViews: 1, maximumInstances: 1,
                                                             maximumLogicalBytes: 1 << 20))
        let selected = try XCTUnwrap(SceneLocalLightSet(lights))
        return try XCTUnwrap(RenderSceneSnapshot(frameIdentifier: 1, interpolationAlpha: 1,
            views: [view], instances: [], budget: budget, localLights: selected))
    }

    func testTileCandidateMatchesForwardIncidentResponseOnFixedSceneAndReducesIncidences() throws {
        let cone = try XCTUnwrap(SceneSpotCone(direction: [0,0,-1], innerCosine: 0.95, outerCosine: 0.7))
        let lights = try [
            light(2, -3, 0, -5, range: 1.5, color: [1,0,0]),
            light(3, 3, 0, -5, range: 1.5, color: [0,1,0], cone: cone),
            // Range straddles near-plane / visible view even though its center is near the viewer.
            light(4, 0, 0, 0.1, range: 1, color: [0,0,1]),
            light(5, 0, 2, -6, range: 1.3, color: [1,1,0], mask: 2)
        ]
        let scene = try snapshot(Array(lights.reversed()))
        let plan = try XCTUnwrap(SceneTileLightPlan(snapshot: scene, viewIdentifier: id, layerMask: 1,
            width: 128, height: 128, tileEdge: 16, maximumMaskBytes: 256, maximumSphereTests: 256))
        XCTAssertEqual(plan.path, .tiled)
        XCTAssertEqual(plan.lights.map { $0.light.identifier.rawValue }, [2,3,4])
        // Compare against the actual existing forward environment selection.
        let view = try XCTUnwrap(scene.views.first)
        let forward = try SceneSnapshotEnvironment(snapshot: scene, view: view, layerMask: 1, frustum: nil)
        XCTAssertEqual(plan.lights.count, forward.lightCount)
        XCTAssertEqual(plan.statistics.forwardPairs, 64 * 3)
        XCTAssertLessThan(plan.statistics.candidatePairs, plan.statistics.forwardPairs)
        XCTAssertEqual(plan.statistics.maskBytes, 256)
        // Same visible local samples under the same camera; no material changes.
        for depth: Float in [0.25, 4, 5, 6, 10] {
            for row in 0..<32 {
                for column in 0..<32 {
                    let x = (2 * (Float(column) + 0.5) / 32 - 1) * depth
                    let y = (1 - 2 * (Float(row) + 0.5) / 32) * depth
                    let point = SIMD3<Float>(x, y, -depth)
                    XCTAssertEqual(plan.candidateRadiance(at: point), plan.forwardRadiance(at: point))
                }
            }
        }
        XCTAssertGreaterThan(try XCTUnwrap(plan.forwardRadiance(at: [-3,0,-5])).x, 0)
        XCTAssertNil(plan.candidateMask(pixelX: -1, pixelY: 0))
        XCTAssertEqual(plan.candidateRadiance(at: [0,0,0.2]), plan.forwardRadiance(at: [0,0,0.2]))
    }

    func testDenseOverlapRetainsAll32LightsAndFallsBackWithoutTruncation() throws {
        let scene = try snapshot((2...33).map {
            try light(UInt64($0), 0, 0, -5, range: 10, color: [1,1,1])
        })
        let dense = try XCTUnwrap(SceneTileLightPlan(snapshot: scene, viewIdentifier: id, width: 64, height: 64,
            maximumMaskBytes: 64, maximumSphereTests: 512))
        XCTAssertEqual(dense.path, .tiled)
        XCTAssertEqual(dense.candidateMask(pixelX: 32, pixelY: 32), UInt32.max)
        XCTAssertEqual(dense.statistics.candidatePairs, dense.statistics.forwardPairs)
        for (bytes, tests) in [(0, 512), (64, 0)] {
            let fallback = try XCTUnwrap(SceneTileLightPlan(snapshot: scene, viewIdentifier: id, width: 64,
                height: 64, maximumMaskBytes: bytes, maximumSphereTests: tests))
            XCTAssertEqual(fallback.path, .forwardFallback)
            XCTAssertEqual(fallback.statistics.maskBytes, 0)
            XCTAssertEqual(fallback.candidateMask(pixelX: 1, pixelY: 1), UInt32.max)
            XCTAssertEqual(fallback.candidateRadiance(at: [0,0,-5]), dense.forwardRadiance(at: [0,0,-5]))
        }
    }

    func testEmptyAndResizePlanAdmission() throws {
        let empty = try snapshot([])
        let plan = try XCTUnwrap(SceneTileLightPlan(snapshot: empty, viewIdentifier: id, width: 33, height: 33,
            maximumMaskBytes: 36, maximumSphereTests: 0))
        XCTAssertEqual(plan.statistics.tileCount, 9)
        XCTAssertEqual(plan.candidateMask(pixelX: 32, pixelY: 32), 0)
        XCTAssertEqual(plan.candidateRadiance(at: [0,0,-1]), .zero)
        XCTAssertNil(SceneTileLightPlan(snapshot: empty, viewIdentifier: id, width: .max, height: 1,
                                        maximumMaskBytes: .max, maximumSphereTests: .max))
        XCTAssertNil(SceneTileLightPlan(snapshot: empty, viewIdentifier: id, width: 20, height: 30,
                                        maximumMaskBytes: .max, maximumSphereTests: .max))
    }
}
