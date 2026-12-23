import AegisCore
@testable import AegisMetal
import Metal
import XCTest

final class SceneTraceRendererTests: XCTestCase {
    private let side = 24
    private func id(_ value: UInt64) -> SceneRenderIdentifier { .init(rawValue: value)! }

    private func renderer(metallic: Float, map: SceneMesh.LinearTexture? = nil) throws -> SceneTraceRenderer {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        func panel(_ name: UInt64, emission: SIMD3<Float>) throws -> SceneRenderMesh {
            let normal: SIMD3<Float> = name == 1 ? [0,0,1] : [0,0,-1]
            let vertices: [SceneMesh.Vertex] = [
                .init(position: [-12,-12,0], normal: normal, uv: [0,0]),
                .init(position: [12,-12,0], normal: normal, uv: [1,0]),
                .init(position: [0,12,0], normal: normal, uv: [0.5,1])
            ]
            let mesh = try XCTUnwrap(SceneMesh(vertices: vertices, indices: name == 1 ? [0,1,2] : [0,2,1],
                linearColor: [1,1,1], metallicRoughness: .init(metallic: metallic, roughness: 0.08),
                metallicRoughnessMap: map, emissiveFactor: emission))
            return SceneRenderMesh(identifier: id(name), mesh: mesh)
        }
        return try SceneTraceRenderer(device: device, meshes: [panel(1, emission: .zero), panel(2, emission: [1,0,0])],
                                      width: side, height: side)
    }

    // A white receiver fills the view. The only source is behind the camera,
    // so direct visibility, sky and screen-space samples cannot produce red.
    private func scene(_ frame: UInt64, emitter: Bool = true, revealX: Double? = nil) throws -> RenderSceneSnapshot {
        let origin = WorldPosition(meters: .zero)!
        let camera = SceneCameraPose(position: origin.offset(by: [revealX ?? 0,0,0])!, orientation: .identity)
        let projection = ScenePerspectiveProjection(verticalFieldOfViewRadians: 1, aspectRatio: 1,
                                                    nearPlaneMeters: 0.1, farPlaneMeters: revealX == nil ? 2.5 : 10)!
        let view = SceneRenderView(identifier: id(1), previousCameraPose: camera, currentCameraPose: camera,
            projection: projection, worldOrigin: origin, maximumAxisOffsetMeters: 100, visibilityMask: 1)!
        func instance(_ name: UInt64, z: Double) -> SceneRenderInstance {
            let pose = SceneRenderPose(position: origin.offset(by: [0,0,z])!, orientation: .identity, scale: revealX != nil && name == 1 ? [0.06,0.06,1] : [1,1,1])!
            return .init(identifier: id(name), entityIdentifier: id(name), meshIdentifier: id(name),
                         previousPose: pose, currentPose: pose, visibilityMask: 1)
        }
        var instances = [instance(1, z: -2)]
        if emitter { instances.append(instance(2, z: revealX == nil ? 1 : -4)) }
        let budget = SceneRenderSnapshotBudget(maximumViews: 1, maximumInstances: 2, maximumLogicalBytes: 65536)!
        return try XCTUnwrap(RenderSceneSnapshot(frameIdentifier: frame, interpolationAlpha: frame.isMultiple(of: 2) ? 0.5 : 1,
            views: [view], instances: instances, budget: budget))
    }

    func testOffscreenEmitterLightsDiffuseReceiverAndMirrorIndependently() throws {
        for mirror in [false, true] {
            let renderer = try renderer(metallic: mirror ? 1 : 0)
            let direct = try renderer.render(scene(1), viewID: id(1), cameraCutEpoch: 0, seed: 0,
                                             diffuse: false, reflections: false)
            XCTAssertTrue(direct.pixels.allSatisfy { $0 == [0,0,0,1] })
            let bounce = try renderer.render(scene(2), viewID: id(1), cameraCutEpoch: 0, seed: 0,
                                             diffuse: !mirror, reflections: mirror)
            XCTAssertEqual(bounce.triangles, 2)
            XCTAssertEqual(bounce.history, .currentFrameOnly(.streamedSceneChanged))
            XCTAssertEqual(bounce.pixels.count, side * side)
            XCTAssertTrue(bounce.pixels.allSatisfy { $0.x.isFinite && $0.y == 0 && $0.z == 0 && $0.w == 1 })
            let red = bounce.pixels.filter { $0.x > 0.9 }.count
            XCTAssertGreaterThan(red, side * side * (mirror ? 95 : 60) / 100, "mirror=\(mirror)")
        }
    }

    func testPrimaryHitGuideIsBoundedAndRejectsStaleFrames() throws {
        let renderer = try renderer(metallic: 0)
        XCTAssertThrowsError(try renderer.copyLastPrimaryHitGuide(maximumPixels: side * side)) {
            XCTAssertEqual($0 as? SceneSnapshotRendererError, .invalidView)
        }
        _ = try renderer.render(scene(1, emitter: false), viewID: id(1), cameraCutEpoch: 0, seed: 0,
                                diffuse: false, reflections: false)
        XCTAssertThrowsError(try renderer.copyLastPrimaryHitGuide(maximumPixels: side * side - 1)) {
            XCTAssertEqual($0 as? SceneSnapshotRendererError, .invalidBudget)
        }
        XCTAssertThrowsError(try renderer.copyLastPrimaryHitGuide(maximumPixels: 524_289)) {
            XCTAssertEqual($0 as? SceneSnapshotRendererError, .invalidBudget)
        }
        let guide = try renderer.copyLastPrimaryHitGuide(maximumPixels: side * side)
        XCTAssertEqual(guide.count, side * side)
        XCTAssertEqual(guide[(side / 2) * side + side / 2].w, 1)
        XCTAssertEqual(guide[(side / 2) * side + side / 2].z, -2, accuracy: 0.0001)
        XCTAssertThrowsError(try renderer.render(scene(2, emitter: false), viewID: id(999),
            cameraCutEpoch: 0, seed: 0, diffuse: false, reflections: false))
        XCTAssertThrowsError(try renderer.copyLastPrimaryHitGuide(maximumPixels: side * side)) {
            XCTAssertEqual($0 as? SceneSnapshotRendererError, .invalidView)
        }
        _ = try renderer.render(scene(3, emitter: false), viewID: id(1), cameraCutEpoch: 1, seed: 0,
                                diffuse: false, reflections: false)
        XCTAssertEqual(try renderer.copyLastPrimaryHitGuide(maximumPixels: side * side), guide)
    }

    func testPrimaryHitGuideTracksOverlapMissAndRecovery() throws {
        let renderer = try renderer(metallic: 0)
        _ = try renderer.render(scene(1, revealX: 0), viewID: id(1), cameraCutEpoch: 0, seed: 0,
                                diffuse: false, reflections: false)
        let overlap = try renderer.copyLastPrimaryHitGuide(maximumPixels: side * side)
        XCTAssertEqual(overlap[(side / 2) * side + side / 2].w, 1)
        XCTAssertEqual(overlap[(side / 2) * side].w, 2)
        _ = try renderer.render(scene(2, revealX: 40), viewID: id(1), cameraCutEpoch: 1, seed: 0,
                                diffuse: false, reflections: false)
        XCTAssertTrue(try renderer.copyLastPrimaryHitGuide(maximumPixels: side * side).allSatisfy { $0.w == 0 })
        _ = try renderer.render(scene(3, revealX: 0), viewID: id(1), cameraCutEpoch: 2, seed: 0,
                                diffuse: false, reflections: false)
        XCTAssertEqual(try renderer.copyLastPrimaryHitGuide(maximumPixels: side * side), overlap)
    }

    func testExtendedTraversalFindsLastLeafAndRecoversAfterExcessTriangle() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        // Only the last primitive of the last full mesh intersects the camera.
        // A stale traversal clamp would skip the entire visible subtree.
        let vertices = [-40, 0].flatMap { x -> [SceneMesh.Vertex] in
            let u = Float(x)
            return [.init(position: [u-4,-4,0], normal: [0,0,1]),
                    .init(position: [u+4,-4,0], normal: [0,0,1]),
                    .init(position: [u,4,0], normal: [0,0,1])]
        }
        func mesh(_ name: UInt64, copies: Int) throws -> SceneRenderMesh {
            let indices: [UInt16] = Array(repeating: [0,1,2] as [UInt16], count: copies).flatMap { $0 } + [3,4,5]
            let value = try XCTUnwrap(SceneMesh(vertices: vertices, indices: indices,
                linearColor: .zero, emissiveFactor: [1,0,0]))
            return SceneRenderMesh(identifier: id(name), mesh: value)
        }
        let renderer = try SceneTraceRenderer(device: device, meshes: [mesh(1,copies: 4095), mesh(2,copies: 0)],
                                              width: 8, height: 8, extendedGeometry: true)
        let view = try scene(1).views[0]
        let budget = try XCTUnwrap(SceneRenderSnapshotBudget(maximumViews: 1, maximumInstances: 9,
                                                             maximumLogicalBytes: 65536))
        func render(_ frame: UInt64, excess: Bool = false) throws -> SceneTraceRenderer.Result {
            let instances = (1...(excess ? 9 : 8)).map { i -> SceneRenderInstance in
                let point = WorldPosition(meters: [i == 8 ? 0 : -20,0,-2])!
                let pose = SceneRenderPose(position: point, orientation: .identity)!
                return .init(identifier: id(UInt64(i)), entityIdentifier: id(UInt64(i)),
                             meshIdentifier: id(i == 9 ? 2 : 1), previousPose: pose, currentPose: pose)
            }
            let input = try XCTUnwrap(RenderSceneSnapshot(frameIdentifier: frame, interpolationAlpha: 1,
                views: [view], instances: instances, budget: budget))
            return try renderer.render(input, viewID: id(1), cameraCutEpoch: 0, seed: 0,
                                       diffuse: false, reflections: false)
        }
        let first = try render(1)
        XCTAssertEqual(first.triangles, 32_768)
        XCTAssertTrue(first.pixels.allSatisfy { $0 == [1,0,0,1] })
        XCTAssertTrue(try render(2).pixels.allSatisfy { $0.w == 2 })
        XCTAssertThrowsError(try render(3, excess: true)) {
            XCTAssertEqual($0 as? SceneSnapshotRendererError, .invalidBudget)
        }
        XCTAssertEqual(try render(4).pixels, first.pixels)
    }

    func testFilterDoesNotDarkenDiffuseTexelsNextToMetal() throws {
        let texels = (0..<512).flatMap { x -> [UInt8] in [0,255,x < 256 ? 0 : 255,255] }
        let map = try XCTUnwrap(SceneMesh.LinearTexture(width: 512, height: 1, rgba: texels))
        let renderer = try renderer(metallic: 1, map: map)
        let sky = try XCTUnwrap(SceneAtmosphere(linearHazeColor: [1,1,1], extinctionPerMeter: 0, wetness: 0))
        let base = try scene(1, emitter: false)
        let budget = SceneRenderSnapshotBudget(maximumViews: 1, maximumInstances: 1, maximumLogicalBytes: 65536)!
        func render(_ frame: UInt64, filtered: Bool) throws -> SceneTraceRenderer.Result {
            let input = try XCTUnwrap(RenderSceneSnapshot(frameIdentifier: frame, interpolationAlpha: 1,
                views: base.views, instances: base.instances, budget: budget, localLights: nil, atmospheres: [id(1):sky]))
            return try renderer.render(input, viewID: id(1), cameraCutEpoch: 0, seed: 0,
                                       reflections: false, spatialFilter: filtered)
        }
        let raw = try render(1, filtered: false)
        let filtered = try render(2, filtered: true)
        let center = side / 2 * side + side / 2
        XCTAssertGreaterThan(raw.pixels[center-1].x, 0.95)
        XCTAssertEqual(raw.pixels[center].x, 0)
        XCTAssertEqual(filtered.history, .currentFrameOnly(.streamedSceneChanged))
        XCTAssertEqual(filtered.pixels, raw.pixels)
    }

    func testCameraRevealRejectsForegroundButReusesVisibleBackground() throws {
        let renderer = try renderer(metallic: 0)
        func direct(_ frame: UInt64, x: Double, epoch: UInt64) throws -> SceneTraceRenderer.Result {
            try renderer.render(scene(frame, revealX: x), viewID: id(1), cameraCutEpoch: epoch,
                                seed: 0, diffuse: false, reflections: false)
        }
        let before = try direct(1, x: 0, epoch: 0)
        let after = try direct(2, x: 0.6, epoch: 0)
        let fresh = try direct(3, x: 0.6, epoch: 1)
        let center = side / 2 * side + side / 2
        XCTAssertEqual(before.pixels[center], [0,0,0,1])
        XCTAssertEqual(after.pixels[center], [1,0,0,1])
        XCTAssertTrue(after.pixels.contains { $0 == [1,0,0,2] })
        XCTAssertEqual(after.pixels.map(\.x), fresh.pixels.map(\.x))
    }

    func testHistoryAccumulatesThenRejectsRemovalCutGapAndFailedFrame() throws {
        let renderer = try renderer(metallic: 1)
        func render(_ frame: UInt64, emitter: Bool = true, epoch: UInt64 = 0,
                    jitter: SIMD2<Float> = .zero) throws -> SceneTraceRenderer.Result {
            try renderer.render(scene(frame, emitter: emitter), viewID: id(1), cameraCutEpoch: epoch,
                                seed: UInt32(frame), jitter: jitter)
        }
        let initial = try render(1)
        XCTAssertEqual(initial.history, .currentFrameOnly(.initial))
        let accumulated = try render(2)
        XCTAssertEqual(accumulated.history, .framesCompatible)
        XCTAssertTrue(accumulated.pixels.allSatisfy { $0.w == 2 })
        XCTAssertTrue(accumulated.pixels.contains { $0.x > 0.9 })
        let removed = try render(3, emitter: false)
        XCTAssertEqual(removed.history, .currentFrameOnly(.streamedSceneChanged))
        XCTAssertTrue(removed.pixels.allSatisfy { $0 == [0,0,0,1] })
        let restored = try render(4)
        XCTAssertEqual(restored.history, .currentFrameOnly(.streamedSceneChanged))
        XCTAssertTrue(restored.pixels.contains { $0.x > 0.9 && $0.w == 1 })
        let cut = try render(5, epoch: 1)
        XCTAssertEqual(cut.history, .currentFrameOnly(.cameraCut))
        XCTAssertTrue(cut.pixels.allSatisfy { $0.w == 1 })
        XCTAssertEqual(try render(7, epoch: 1).history, .currentFrameOnly(.skippedFrame))
        XCTAssertThrowsError(try render(8, epoch: 1, jitter: [0.6,0])) {
            XCTAssertEqual($0 as? SceneSnapshotRendererError, .invalidView)
        }
        let retry = try render(8, epoch: 1)
        XCTAssertEqual(retry.history, .currentFrameOnly(.initial))
        XCTAssertTrue(retry.pixels.allSatisfy { $0.w == 1 })
        XCTAssertTrue(try render(9, epoch: 1).pixels.allSatisfy { $0.w == 2 })
    }
}
