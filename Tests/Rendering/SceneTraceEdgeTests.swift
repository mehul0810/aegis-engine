import AegisCore
import AegisMetal
import Metal
import XCTest

final class SceneTraceEdgeTests: XCTestCase {
    func testMovingSilhouetteAgainstAnalyticPixelCoverage() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let side = 32
        let id = SceneRenderIdentifier(rawValue: 1)!
        let origin = WorldPosition(meters: .zero)!
        // This emissive half plane fills x+y <= 0 across the entire view.
        let mesh = try XCTUnwrap(SceneMesh(vertices: [
            .init(position: [-4,-4,-1], normal: [0,0,1]),
            .init(position: [4,-4,-1], normal: [0,0,1]),
            .init(position: [-4,4,-1], normal: [0,0,1])
        ], indices: [0,1,2], linearColor: .zero, emissiveFactor: [1,1,1]))
        func makeRenderer() throws -> SceneTraceRenderer {
            try SceneTraceRenderer(device: device, meshes: [.init(identifier: id, mesh: mesh)],
                                   width: side, height: side)
        }
        let control = try makeRenderer()
        let candidate = try makeRenderer()
        let projection = try XCTUnwrap(ScenePerspectiveProjection(verticalFieldOfViewRadians: .pi/2,
            aspectRatio: 1, nearPlaneMeters: 0.1, farPlaneMeters: 10))
        let pose = SceneRenderPose(position: origin, orientation: .identity)!
        let instance = SceneRenderInstance(identifier: id, entityIdentifier: id, meshIdentifier: id,
                                            previousPose: pose, currentPose: pose)
        let budget = SceneRenderSnapshotBudget(maximumViews: 1, maximumInstances: 1, maximumLogicalBytes: 65536)!
        var pointError = 0.0, edgeError = 0.0
        for i in 0..<16 {
            // Translation sweeps two full pixels, avoiding exact raster ties.
            let phase = (Double(i) + 0.5) / 8 - 1
            let position = origin.offset(by: [2 * phase / Double(side),0,0])!
            let camera = SceneCameraPose(position: position, orientation: .identity)
            let view = try XCTUnwrap(SceneRenderView(identifier: id, previousCameraPose: camera,
                currentCameraPose: camera, projection: projection, worldOrigin: origin, maximumAxisOffsetMeters: 10))
            let scene = try XCTUnwrap(RenderSceneSnapshot(frameIdentifier: UInt64(i+1), interpolationAlpha: 1,
                views: [view], instances: [instance], budget: budget))
            let raw = try control.render(scene, viewID: id, cameraCutEpoch: 0, seed: 0,
                                         diffuse: false, reflections: false)
            let aa = try candidate.render(scene, viewID: id, cameraCutEpoch: 0, seed: 0,
                                          diffuse: false, reflections: false, edgeAntialiasing: true)
            for y in 2..<(side-2) {
                for x in 2..<(side-2) {
                    let p = side*y+x
                    let d = Double(y-x) - phase
                    let t = max(0, 1-abs(d))
                    let area = d < 0 ? 0.5*t*t : 1-0.5*t*t
                    let a = Double(raw.pixels[p].x) - area
                    let b = Double(aa.pixels[p].x) - area
                    pointError += a*a
                    edgeError += b*b
                    if abs(d) >= 1 {
                        XCTAssertEqual(b, 0)
                    } else {
                        XCTAssertEqual(aa.pixels[p].w, 1)
                    }
                }
            }
        }
        XCTAssertGreaterThan(pointError, 1)
        XCTAssertLessThan(edgeError, pointError * 0.55)
    }
}
