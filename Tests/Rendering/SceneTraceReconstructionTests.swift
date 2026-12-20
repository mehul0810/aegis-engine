import AegisCore
import AegisMetal
import Metal
import XCTest

final class SceneTraceReconstructionTests: XCTestCase {
    func testFourPhasesRecoverNativeCheckerDetailAndCutRestarts() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        // With a 90-degree FOV the view spans two metres at z = -1.
        // UVs cover eight metres, so each native pixel hits one texel center.
        // A single low-resolution phase sees only one checker color.
        let side = 32
        let dimension = side * 4
        var pixels = [UInt8]()
        for y in 0..<dimension {
            for x in 0..<dimension {
                let value: UInt8 = (x+y).isMultiple(of: 2) ? 255 : 0
                pixels += [value, value, value, 255]
            }
        }
        let map = try XCTUnwrap(SceneMesh.BaseColor(width: dimension, height: dimension, rgba: pixels))
        let mesh = try XCTUnwrap(SceneMesh(vertices: [
            .init(position: [-4,-4,-1], normal: [0,0,1], uv: [0,0]),
            .init(position: [4,-4,-1], normal: [0,0,1], uv: [1,0]),
            .init(position: [0,4,-1], normal: [0,0,1], uv: [0.5,1])
        ], indices: [0,1,2], linearColor: [1,1,1], baseColor: map))
        let id = SceneRenderIdentifier(rawValue: 1)!
        let meshes = [SceneRenderMesh(identifier: id, mesh: mesh)]
        let origin = WorldPosition(meters: .zero)!
        let camera = SceneCameraPose(position: origin, orientation: .identity)
        let projection = try XCTUnwrap(ScenePerspectiveProjection(verticalFieldOfViewRadians: .pi / 2,
            aspectRatio: 1, nearPlaneMeters: 0.1, farPlaneMeters: 10))
        let light = try XCTUnwrap(SceneRenderDirectionalLight(directionTowardLight: [0,0,1],
            linearColor: [1,1,1], intensity: 3))
        let view = try XCTUnwrap(SceneRenderView(identifier: id, previousCameraPose: camera,
            currentCameraPose: camera, projection: projection, worldOrigin: origin,
            maximumAxisOffsetMeters: 20, directionalLight: light))
        let pose = SceneRenderPose(position: origin, orientation: .identity)!
        let instance = SceneRenderInstance(identifier: id, entityIdentifier: id, meshIdentifier: id,
                                            previousPose: pose, currentPose: pose)
        let budget = SceneRenderSnapshotBudget(maximumViews: 1, maximumInstances: 1, maximumLogicalBytes: 65536)!
        func draw(_ renderer: SceneTraceRenderer, frame: UInt64, jitter: SIMD2<Float>, epoch: UInt64 = 0)
            throws -> SceneTraceRenderer.Result {
            let scene = try XCTUnwrap(RenderSceneSnapshot(frameIdentifier: frame, interpolationAlpha: 1,
                views: [view], instances: [instance], budget: budget))
            return try renderer.render(scene, viewID: id, cameraCutEpoch: epoch, seed: 0,
                                       jitter: jitter, diffuse: false, reflections: false)
        }
        let native = try SceneTraceRenderer(device: device, meshes: meshes, width: side, height: side)
        let reference = try draw(native, frame: 1, jitter: .zero)
        let scaled = try SceneTraceRenderer(device: device, meshes: meshes, width: side/2, height: side/2,
                                           reconstructionScale: 2)
        let phases: [SIMD2<Float>] = [[-0.25,-0.25],[0.25,-0.25],[-0.25,0.25],[0.25,0.25]]
        let first = try draw(scaled, frame: 1, jitter: phases[0])
        XCTAssertEqual(first.pixels.count, side * side)
        func error(_ image: SceneTraceRenderer.Result) -> Float {
            var total: Float = 0
            for (a,b) in zip(image.pixels,reference.pixels) {
                total += abs(Float(a.x) - Float(b.x))
            }
            return total / Float(side * side)
        }
        XCTAssertGreaterThan(error(first), 0.4)
        var resolved = first
        for i in 1..<32 {
            resolved = try draw(scaled, frame: UInt64(i+1), jitter: phases[i % 4])
        }
        XCTAssertTrue(resolved.pixels.allSatisfy { $0.w == 32 })
        XCTAssertLessThan(error(resolved), error(first) * 0.6)
        let cut = try draw(scaled, frame: 33, jitter: phases[0], epoch: 1)
        XCTAssertEqual(cut.history, .currentFrameOnly(.cameraCut))
        XCTAssertEqual(cut.pixels, first.pixels)
    }
}
