import AegisCore
import AegisMetal
import Metal
import XCTest

/// Offscreen planar paint control. Uses a flat receiver with a foreground occluder.
final class SurfaceMarkTests: XCTestCase {
    func testClippedPanelPaintAtTwoDistances() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        func id(_ value: UInt64) -> SceneRenderIdentifier { SceneRenderIdentifier(rawValue: value)! }
        let origin = try XCTUnwrap(WorldPosition(meters: [0, 0, 0]))
        let camera = SceneCameraPose(position: origin, orientation: .identity)
        let view = try XCTUnwrap(SceneRenderView(identifier: id(1), previousCameraPose: camera,
            currentCameraPose: camera, projection: XCTUnwrap(ScenePerspectiveProjection(
                verticalFieldOfViewRadians: .pi / 2, aspectRatio: 1, nearPlaneMeters: 0.1, farPlaneMeters: 100)),
            worldOrigin: origin, maximumAxisOffsetMeters: 100))
        func quad(_ key: UInt64, _ color: SIMD3<Float>) throws -> SceneRenderMesh {
            let points: [SIMD3<Float>] = [[-0.5,-0.5,0], [0.5,-0.5,0], [-0.5,0.5,0], [0.5,0.5,0]]
            let vertices = points.map { SceneMesh.Vertex(position: $0, normal: [0,0,1]) }
            let mesh = try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0,1,2,2,1,3], linearColor: color))
            return SceneRenderMesh(identifier: id(key), mesh: mesh)
        }
        let panel: SIMD3<Float> = [0.2, 0.2, 0.2]
        let paint: SIMD3<Float> = [1, 0.2, 0.2]
        let mark = try XCTUnwrap(PlanarSurfaceMark(minimum: [0,-0.5], maximum: [1.6,0.5],
            linearColor: paint, opacity: 0.5, lifetime: 0..<2))
        func placement(_ tick: Int) -> PlanarSurfaceMark.Placement? {
            mark.placement(at: UInt64(tick), receiverSize: [2,2], linearAlbedo: panel)
        }
        let initial = try XCTUnwrap(placement(0))
        XCTAssertEqual(initial.linearColor, (paint + panel) * 0.5)
        XCTAssertNil(placement(2))
        XCTAssertNil(mark.placement(at: 0, receiverSize: [.nan, 1], linearAlbedo: panel))
        XCTAssertNil(PlanarSurfaceMark(minimum: .zero, maximum: [1,1],
            linearColor: paint, opacity: .nan, lifetime: 0..<2))
        XCTAssertNil(mark.placement(at: 1, offset: [.nan, 0], receiverSize: [2,2], linearAlbedo: panel))
        XCTAssertNil(mark.placement(at: 1, offset: [2, 0], receiverSize: [2,2], linearAlbedo: panel))
        let renderer = try SceneSnapshotRenderer(device: device, color: .rgba16Float, meshes: [
            quad(2, panel), quad(3, [0,0,1]), quad(4, initial.linearColor)])
        let targets = try SceneSnapshotRenderTargetSet(device: device, colorPixelFormat: .rgba16Float,
            width: 128, height: 128, allocationBudgetBytes: 1_048_576)
        let buffer = try XCTUnwrap(device.makeBuffer(length: 131072, options: .storageModeShared))
        let targetBytes = targets.colorTexture.allocatedSize + targets.depthTexture.allocatedSize
        XCTAssertLessThanOrEqual(targetBytes, 1_048_576)
        print("Surface mark target bytes \(targetBytes) readback bytes \(buffer.allocatedSize)")
        let budget = try XCTUnwrap(SceneRenderSnapshotBudget(maximumViews: 1, maximumInstances: 3,
                                                             maximumLogicalBytes: 65536))
        for distance in [2, 4] {
            var gpu = [Double]()
            func render(tick: Int, outside: Bool = false, occluded: Bool = true,
                        moving: Bool = false, timed: Bool = false) throws -> [SIMD4<Float16>] {
                func instance(_ key: UInt64, x: Double, z: Double, width: Float, height: Float) throws -> SceneRenderInstance {
                    let position = try XCTUnwrap(origin.offset(by: [x, 0, z - Double(distance)]))
                    let pose = try XCTUnwrap(SceneRenderPose(position: position, orientation: .identity,
                                                             scale: [width,height,1]))
                    return SceneRenderInstance(identifier: id(10 + key), entityIdentifier: id(10 + key),
                        meshIdentifier: id(key), previousPose: pose, currentPose: pose)
                }
                let center: Double = outside ? 30 : 0
                var items = try [instance(2, x: center, z: 0, width: 2, height: 2),
                                 instance(3, x: center, z: 0.02, width: 0.5, height: 2)]
                if !occluded { items.removeLast() }
                let shift = SIMD2<Float>(-0.5 * Float(tick), 0)
                let projected = moving ? mark.placement(at: UInt64(tick), offset: shift,
                    receiverSize: [2,2], linearAlbedo: panel) : placement(tick)
                if let paint = projected {
                    items.append(try instance(4, x: center + Double(paint.center.x), z: 0.01,
                                              width: paint.size.x, height: paint.size.y))
                }
                let scene = try XCTUnwrap(RenderSceneSnapshot(frameIdentifier: UInt64(tick + 1), interpolationAlpha: 1,
                    views: [view], instances: items, budget: budget))
                let frame = try renderer.beginFrame()
                defer { frame.abandon() }
                let stats = try renderer.encodeScheduled(snapshot: scene, viewIdentifier: id(1), renderTargets: targets,
                    pass: targets.makeRenderPassDescriptor(), frame: frame, cameraFrustumCullingEnabled: true)
                XCTAssertEqual(stats.submittedInstances, outside ? 0 : items.count)
                if !timed {
                    try frame.withBlitCommandEncoder { blit in
                        blit.copy(from: targets.colorTexture, sourceSlice: 0, sourceLevel: 0,
                            sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0), sourceSize: MTLSize(width: 128, height: 128, depth: 1),
                            to: buffer, destinationOffset: 0, destinationBytesPerRow: 1024, destinationBytesPerImage: 131072)
                    }
                }
                try frame.submit()
                try frame.waitUntilCompleted()
                XCTAssertEqual(frame.status, .completed)
                if timed {
                    gpu.append((frame.gpuEndTime - frame.gpuStartTime) * 1000)
                    return []
                }
                let start = buffer.contents().assumingMemoryBound(to: SIMD4<Float16>.self)
                return Array(UnsafeBufferPointer(start: start, count: 128 * 128))
            }
            let base = try render(tick: 2)
            let painted = try render(tick: 0)
            let side = 64 / distance
            let changed = base.indices.filter { base[$0] != painted[$0] }
            let expected = base.indices.filter {
                (64 + side / 4 ..< 64 + side).contains($0 % 128) &&
                (64 - side / 2 ..< 64 + side / 2).contains($0 / 128)
            }
            XCTAssertEqual(changed, expected)
            let sample = 64 * 128 + 64 + side / 2
            XCTAssertGreaterThan(painted[sample].x, base[sample].x)
            XCTAssertEqual(try render(tick: 1), painted)
            XCTAssertEqual(try render(tick: 2), base)
            XCTAssertEqual(try render(tick: 1, outside: true), try render(tick: 2, outside: true))
            // Measure coverage from a paired render without the foreground
            // post. Lost visible pixels do not count hardware shader invocations.
            let clear = try render(tick: 2, occluded: false)
            for moving in [false, true] {
                let visible = try render(tick: 1, moving: moving)
                let unblocked = try render(tick: 1, occluded: false, moving: moving)
                let raw = clear.indices.filter { clear[$0] != unblocked[$0] }
                let surviving = base.indices.filter { base[$0] != visible[$0] }
                let left = moving ? 64 - side / 2 : 64
                let reference = clear.indices.filter {
                    (left ..< 64 + side).contains($0 % 128) &&
                    (64 - side / 2 ..< 64 + side / 2).contains($0 / 128)
                }
                XCTAssertEqual(raw, reference)
                XCTAssertEqual(surviving, reference.filter {
                    !(64 - side / 4 ..< 64 + side / 4).contains($0 % 128)
                })
                XCTAssertEqual(surviving.count, moving ? side * side : side * side * 3 / 4)
                print("Panel \(distance)m moving \(moving) covered \(raw.count) visible \(surviving.count)")
            }
            XCTAssertEqual(try render(tick: 2, moving: true), base)
            if ProcessInfo.processInfo.environment["AEGIS_MEASURE_MARKS"] == "1" {
                for _ in 0..<20 { _ = try render(tick: 1, moving: true, timed: true) }
                XCTAssertTrue(gpu.allSatisfy { $0 > 0 })
                let p95 = gpu.sorted()[18]
                XCTAssertLessThan(p95, 33.34)
                print("Panel \(distance)m moving GPU p95 ms \(p95)")
            }
        }
    }
}
