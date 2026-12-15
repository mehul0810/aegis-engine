import AegisCore
import AegisMetal
import Foundation
import Metal
import XCTest

final class StreetLocalLightTests: XCTestCase {
    func testStreetWithOverlappingPointAndSpotLights() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        func id(_ value: UInt64) -> SceneRenderIdentifier { SceneRenderIdentifier(rawValue: value)! }
        let origin = try XCTUnwrap(WorldPosition(meters: [0, 0, 0]))
        let camera = SceneCameraPose(position: origin, orientation: .identity)
        let view = try XCTUnwrap(SceneRenderView(identifier: id(1), previousCameraPose: camera,
            currentCameraPose: camera, projection: XCTUnwrap(ScenePerspectiveProjection(
                verticalFieldOfViewRadians: .pi / 3, aspectRatio: 1, nearPlaneMeters: 0.1, farPlaneMeters: 100)),
            worldOrigin: origin, maximumAxisOffsetMeters: 100))
        var meshes: [SceneRenderMesh] = []
        var instances: [SceneRenderInstance] = []
        let pose = try XCTUnwrap(SceneRenderPose(position: origin, orientation: .identity))
        func panel(_ key: UInt64, _ points: [SIMD3<Float>], _ normal: SIMD3<Float>, _ color: SIMD3<Float>) throws {
            let mesh = try XCTUnwrap(SceneMesh(vertices: points.map { .init(position: $0, normal: normal) },
                indices: [0, 1, 2, 2, 1, 3], linearColor: color))
            meshes.append(.init(identifier: id(key), mesh: mesh))
            instances.append(.init(identifier: id(10 + key), entityIdentifier: id(10 + key),
                meshIdentifier: id(key), previousPose: pose, currentPose: pose))
        }
        // Road, raised sidewalk and shopfront at the end of the street.
        try panel(2, [[-4,-1.6,-1],[2,-1.6,-1],[-4,-1.6,-9],[2,-1.6,-9]], [0,1,0], [0.15,0.15,0.15])
        try panel(3, [[2,-1.45,-1],[6,-1.45,-1],[2,-1.45,-9],[6,-1.45,-9]], [0,1,0], [0.4,0.4,0.4])
        try panel(4, [[-6,-1.6,-9],[6,-1.6,-9],[-6,4,-9],[6,4,-9]], [0,0,1], [0.4,0.3,0.2])
        let renderer = try SceneSnapshotRenderer(device: device, color: .rgba16Float, meshes: meshes)
        let targets = try SceneSnapshotRenderTargetSet(device: device, colorPixelFormat: .rgba16Float,
            width: 256, height: 256, allocationBudgetBytes: 4_194_304)
        let buffer = try XCTUnwrap(device.makeBuffer(length: 256 * 256 * 8, options: .storageModeShared))
        let cone = try XCTUnwrap(SceneSpotCone(direction: [0,-0.5,-1], innerCosine: 0.85, outerCosine: 0.4))
        let lights = try (0..<33).map { i -> SceneLocalLight in
            let point = try XCTUnwrap(origin.offset(by: [Double(i % 8) - 3.5, 2, -3 - Double(i / 8)]))
            return try XCTUnwrap(SceneLocalLight(identifier: id(UInt64(100 + i)), position: point,
                linearColor: [1,0.8,0.6], intensity: 0.5, rangeMeters: 12, spotCone: i % 2 == 0 ? nil : cone))
        }
        let budget = try XCTUnwrap(SceneRenderSnapshotBudget(maximumViews: 1, maximumInstances: 3,
                                                             maximumLogicalBytes: 1_048_576))
        func scene(_ count: Int) throws -> RenderSceneSnapshot? {
            RenderSceneSnapshot(frameIdentifier: 1, interpolationAlpha: 1, views: [view], instances: instances,
                budget: budget, localLights: try XCTUnwrap(SceneLocalLightSet(Array(lights.prefix(count)))))
        }
        func draw(_ snapshot: RenderSceneSnapshot, count: Int, capture: Bool) throws -> (Double, Double) {
            let start = ProcessInfo.processInfo.systemUptime
            let frame = try renderer.beginFrame()
            defer { frame.abandon() }
            let stats = try renderer.encodeScheduled(snapshot: snapshot, viewIdentifier: id(1), renderTargets: targets,
                pass: targets.makeRenderPassDescriptor(), frame: frame, cameraFrustumCullingEnabled: true)
            if capture {
                try frame.withBlitCommandEncoder { blit in
                    blit.copy(from: targets.colorTexture, sourceSlice: 0, sourceLevel: 0,
                        sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0), sourceSize: MTLSize(width: 256, height: 256, depth: 1),
                        to: buffer, destinationOffset: 0, destinationBytesPerRow: 2048, destinationBytesPerImage: 524288)
                }
            }
            try frame.submit()
            let cpu = (ProcessInfo.processInfo.systemUptime - start) * 1000
            try frame.waitUntilCompleted()
            XCTAssertEqual(frame.status, .completed)
            XCTAssertEqual(stats.submittedLocalLights, count)
            return (cpu, (frame.gpuEndTime - frame.gpuStartTime) * 1000)
        }
        var previous: Float16 = -1
        for count in [0, 1, 8, 32] {
            let snapshot = try XCTUnwrap(scene(count))
            _ = try draw(snapshot, count: count, capture: true)
            let image = Data(bytes: buffer.contents(), count: buffer.length)
            let red = buffer.contents().assumingMemoryBound(to: Float16.self)[(128 * 256 + 128) * 4]
            XCTAssertTrue(red.isFinite)
            XCTAssertGreaterThan(red, previous)
            previous = red
            if count == 32 { XCTAssertNil(try scene(33)) }
            _ = try draw(snapshot, count: count, capture: true)
            XCTAssertEqual(Data(bytes: buffer.contents(), count: buffer.length), image)
            if ProcessInfo.processInfo.environment["AEGIS_MEASURE_LIGHTS"] == "1" {
                for _ in 0..<5 { _ = try draw(snapshot, count: count, capture: false) }
                let times = try (0..<30).map { _ in try draw(snapshot, count: count, capture: false) }
                let cpu = times.map { $0.0 }.sorted()[28]
                let gpu = times.map { $0.1 }.sorted()[28]
                print("Street lights \(count) p95 ms CPU submit \(cpu) GPU \(gpu)")
                XCTAssertTrue(times.allSatisfy { $0.1 > 0 })
                XCTAssertLessThan(cpu, 33.34)
                XCTAssertLessThan(gpu, 33.34)
            }
        }
    }
}
