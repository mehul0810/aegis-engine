import AegisCore
import AegisMetal
import Foundation
import Metal
import XCTest

/// Independent, windowless linear-light checks at the exact center pixel.
final class SceneEnvironmentTests: XCTestCase {
    private func id(_ value: UInt64) -> SceneRenderIdentifier { SceneRenderIdentifier(rawValue: value)! }

    private struct Harness {
        let renderer: SceneSnapshotRenderer
        let targets: SceneSnapshotRenderTargetSet
        let readback: any MTLBuffer
        let width = 17
        let rowBytes = 256

        init(device: any MTLDevice, normal: SIMD3<Float> = [0, 0, 1], pbr: Bool = false,
             mask: UInt8? = nil, budget: SceneSnapshotRendererBudget = .standard) throws {
            let vertices = [
                SceneMesh.Vertex(position: [-2, -2, 0], normal: normal),
                SceneMesh.Vertex(position: [2, -2, 0], normal: normal),
                SceneMesh.Vertex(position: [0, 2, 0], normal: normal)
            ]
            let map = try mask.map { alpha in
                try XCTUnwrap(SceneMesh.LinearTexture(width: 1, height: 1, rgba: [0, 255, 0, alpha]))
            }
            let mesh = try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0, 1, 2],
                                               linearColor: [0.5, 0.5, 0.5],
                                               metallicRoughness: pbr ? .init(metallic: 0, roughness: 0.9) : nil,
                                               metallicRoughnessMap: map))
            renderer = try SceneSnapshotRenderer(device: device, color: .rgba16Float,
                meshes: [.init(identifier: SceneRenderIdentifier(rawValue: 4)!, mesh: mesh)], budget: budget)
            targets = try SceneSnapshotRenderTargetSet(device: device, colorPixelFormat: .rgba16Float,
                                                        width: 17, height: 17, allocationBudgetBytes: 1_048_576)
            readback = try XCTUnwrap(device.makeBuffer(length: 256 * 17, options: .storageModeShared))
        }

        func render(_ snapshot: RenderSceneSnapshot, view: SceneRenderIdentifier,
                    layers: UInt64 = .max, cull: Bool = false) throws -> (SIMD3<Float>, Int) {
            let frame = try renderer.beginFrame()
            defer { frame.abandon() }
            let statistics = try renderer.encode(snapshot: snapshot, viewIdentifier: view, layerMask: layers,
                renderTargets: targets, pass: targets.makeRenderPassDescriptor(), frame: frame,
                cameraFrustumCullingEnabled: cull)
            try frame.withBlitCommandEncoder { blit in
                blit.copy(from: targets.colorTexture, sourceSlice: 0, sourceLevel: 0,
                          sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                          sourceSize: MTLSize(width: width, height: width, depth: 1),
                          to: readback, destinationOffset: 0, destinationBytesPerRow: rowBytes,
                          destinationBytesPerImage: rowBytes * width)
            }
            try frame.submit()
            try frame.waitUntilCompleted()
            XCTAssertEqual(frame.status, .completed, frame.error?.localizedDescription ?? "")
            let offset = ((width / 2) * rowBytes + (width / 2) * 8) / 2
            let bits = readback.contents().assumingMemoryBound(to: UInt16.self)
            let rgb = SIMD3(Float(Float16(bitPattern: bits[offset])), Float(Float16(bitPattern: bits[offset + 1])),
                            Float(Float16(bitPattern: bits[offset + 2])))
            XCTAssertTrue(rgb.x.isFinite && rgb.y.isFinite && rgb.z.isFinite)
            return (rgb, statistics.submittedLocalLights)
        }
    }

    private func view(_ identifier: UInt64, origin: WorldPosition, mask: UInt64 = .max) throws -> SceneRenderView {
        let camera = SceneCameraPose(position: origin, orientation: .identity)
        let projection = try XCTUnwrap(ScenePerspectiveProjection(verticalFieldOfViewRadians: .pi / 3,
            aspectRatio: 1, nearPlaneMeters: 0.1, farPlaneMeters: 100))
        let key = try XCTUnwrap(SceneRenderDirectionalLight(directionTowardLight: [0, 0, 1],
                                                             linearColor: [1, 1, 1], intensity: 0))
        return try XCTUnwrap(SceneRenderView(identifier: id(identifier), previousCameraPose: camera,
            currentCameraPose: camera, projection: projection, worldOrigin: origin,
            maximumAxisOffsetMeters: 100, visibilityMask: mask, directionalLight: key))
    }

    private func light(origin: WorldPosition, z: Double = -2, range: Float = 4, mask: UInt64 = .max,
                       cone: SceneSpotCone? = nil) throws -> SceneLocalLight {
        try XCTUnwrap(SceneLocalLight(identifier: id(10), position: XCTUnwrap(origin.offset(by: [0, 0, z])),
            linearColor: [1, 0.7, 0.4], intensity: 2, rangeMeters: range,
            visibilityMask: mask, spotCone: cone))
    }

    private func snapshot(origin: WorldPosition, views: [SceneRenderView], lights: [SceneLocalLight] = [],
                          atmospheres: [SceneRenderIdentifier: SceneAtmosphere] = [:],
                          rain: SceneRainVolume? = nil) throws -> RenderSceneSnapshot {
        let pose = try XCTUnwrap(SceneRenderPose(position: XCTUnwrap(origin.offset(by: [0, 0, -3])),
                                                orientation: .identity))
        let instance = SceneRenderInstance(identifier: id(2), entityIdentifier: id(3), meshIdentifier: id(4),
                                           previousPose: pose, currentPose: pose)
        let budget = try XCTUnwrap(SceneRenderSnapshotBudget(maximumViews: 2, maximumInstances: 1,
                                                              maximumLogicalBytes: 1_048_576))
        return try XCTUnwrap(RenderSceneSnapshot(frameIdentifier: 1, interpolationAlpha: 1, views: views,
            instances: [instance], budget: budget, localLights: SceneLocalLightSet(lights), atmospheres: atmospheres, rain: rain))
    }

    func testPointLightFalloffAndSpotCutoffMatchIndependentCPUReference() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let origin = try XCTUnwrap(WorldPosition(meters: .zero))
        let camera = try view(1, origin: origin)
        let harness = try Harness(device: device)
        let baseline = try harness.render(snapshot(origin: origin, views: [camera], atmospheres: [id(1): .neutral]),
                                          view: id(1)).0
        XCTAssertGreaterThan(baseline.x, 0.05, "The center pixel must hit the triangle")
        let point = try light(origin: origin)
        let active = try snapshot(origin: origin, views: [camera], lights: [point], atmospheres: [id(1): .neutral])
        let (lit, count) = try harness.render(active, view: id(1))
        XCTAssertEqual(count, 1)
        let selected = try XCTUnwrap(active.lightsByView[id(1)]?.first)
        let incident = try XCTUnwrap(selected.radiance(at: [0, 0, -3]))
        // The untextured neutral material's ambient is base * 0.4 and its local
        // point response is base * incident * dot(normal, light direction).
        XCTAssertEqual((lit.x - baseline.x) / baseline.x, incident.x / 0.4, accuracy: 0.03)
        let farther = try light(origin: origin, z: 0)
        let farPixel = try harness.render(snapshot(origin: origin, views: [camera], lights: [farther],
                                                    atmospheres: [id(1): .neutral]), view: id(1)).0
        XCTAssertGreaterThan(lit.x, farPixel.x)
        XCTAssertGreaterThan(farPixel.x, baseline.x)
        let outside = try light(origin: origin, z: 1)
        let outsidePixel = try harness.render(snapshot(origin: origin, views: [camera], lights: [outside],
                                                        atmospheres: [id(1): .neutral]), view: id(1)).0
        XCTAssertEqual(outsidePixel.x, baseline.x, accuracy: 0.001)
        let inward = try XCTUnwrap(SceneSpotCone(direction: [0, 0, -1], innerCosine: 0.95, outerCosine: 0.8))
        let sideways = try XCTUnwrap(SceneSpotCone(direction: [1, 0, 0], innerCosine: 0.95, outerCosine: 0.8))
        let inPixel = try harness.render(snapshot(origin: origin, views: [camera], lights: [light(origin: origin, cone: inward)],
                                                   atmospheres: [id(1): .neutral]), view: id(1)).0
        let outPixel = try harness.render(snapshot(origin: origin, views: [camera], lights: [light(origin: origin, cone: sideways)],
                                                    atmospheres: [id(1): .neutral]), view: id(1)).0
        XCTAssertEqual(inPixel.x, lit.x, accuracy: 0.001)
        XCTAssertEqual(outPixel.x, baseline.x, accuracy: 0.001)
    }

    func testViewAndRenderLayerMasksAndLargeOriginAreIsolated() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let harness = try Harness(device: device)
        func observations(_ x: Double) throws -> (SIMD3<Float>, SIMD3<Float>, SIMD3<Float>) {
            let origin = try XCTUnwrap(WorldPosition(meters: [x, 0, -x]))
            let first = try view(1, origin: origin, mask: 3)
            let second = try view(5, origin: origin, mask: 2)
            let value = try snapshot(origin: origin, views: [first, second], lights: [light(origin: origin, mask: 1)],
                                     atmospheres: [id(1): .neutral, id(5): .neutral])
            let a = try harness.render(value, view: id(1), layers: 1)
            let b = try harness.render(value, view: id(1), layers: 2)
            let c = try harness.render(value, view: id(5), layers: 2)
            XCTAssertEqual(a.1, 1)
            XCTAssertEqual(b.1, 0)
            XCTAssertEqual(c.1, 0)
            XCTAssertGreaterThan(a.0.x, b.0.x)
            XCTAssertEqual(b.0.x, c.0.x, accuracy: 0.001)
            return (a.0, b.0, c.0)
        }
        let local = try observations(0)
        let shifted = try observations(1e12)
        XCTAssertEqual(local.0.x, shifted.0.x, accuracy: 0.001)
        XCTAssertEqual(local.1.x, shifted.1.x, accuracy: 0.001)
        XCTAssertEqual(local.2.x, shifted.2.x, accuracy: 0.001)
    }

    func testRangeCullingUsesEachInterpolatedCameraAndKeepsOverlappingLights() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let harness = try Harness(device: device)
        let origin = try XCTUnwrap(WorldPosition(meters: [1e12, 0, -1e12]))
        let first = try view(1, origin: origin)
        let moved = SceneCameraPose(position: try XCTUnwrap(origin.offset(by: [30, 0, 0])),
                                    orientation: .identity)
        let second = try XCTUnwrap(SceneRenderView(identifier: id(2), previousCameraPose: first.currentCameraPose,
            currentCameraPose: moved, projection: first.projection, worldOrigin: origin,
            maximumAxisOffsetMeters: 100))
        func emitter(_ key: UInt64, _ offset: SIMD3<Double>, _ range: Float) throws -> SceneLocalLight {
            try XCTUnwrap(SceneLocalLight(identifier: id(key), position: XCTUnwrap(origin.offset(by: offset)),
                linearColor: [1, 1, 1], intensity: 6, rangeMeters: range))
        }
        let lights = try [
            emitter(10, [0, 0, -2], 4),
            // Its center is offscreen, but the sphere still lights the center of the triangle.
            emitter(11, [2, 0, -1], 5),
            emitter(12, [30, 0, -2], 1),
            emitter(13, [0, 0, 20], 1)
        ]
        let value = try snapshot(origin: origin, views: [first, second], lights: lights)
        let full = try harness.render(value, view: id(1))
        let filtered = try harness.render(value, view: id(1), cull: true)
        XCTAssertEqual(full.1, 4)
        XCTAssertEqual(filtered.1, 2)
        XCTAssertEqual(filtered.0, full.0)
        XCTAssertEqual(try harness.render(value, view: id(2), cull: true).1, 1)
        let midway = try XCTUnwrap(RenderSceneSnapshot(frameIdentifier: 2, interpolationAlpha: 0.5,
            views: value.views, instances: value.instances,
            budget: XCTUnwrap(SceneRenderSnapshotBudget(maximumViews: 2, maximumInstances: 1,
                                                        maximumLogicalBytes: 1_048_576)),
            localLights: SceneLocalLightSet(lights)))
        XCTAssertEqual(try harness.render(midway, view: id(2), cull: true).1, 0)
        let invalid = try snapshot(origin: origin, views: [first],
                                   lights: [emitter(21, [80, 0, -2], .leastNonzeroMagnitude)])
        XCTAssertThrowsError(try harness.render(invalid, view: id(1), cull: true)) {
            XCTAssertEqual($0 as? SceneSnapshotRendererError, .invalidView)
        }
    }

    func testPerViewHazeMatchesBeerLambertAndNeutralHasNoEffect() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let origin = try XCTUnwrap(WorldPosition(meters: .zero))
        let first = try view(1, origin: origin)
        let second = try view(5, origin: origin)
        let harness = try Harness(device: device)
        let omitted = try harness.render(snapshot(origin: origin, views: [first, second]), view: id(1)).0
        let neutral = try harness.render(snapshot(origin: origin, views: [first, second],
                                                   atmospheres: [id(1): .neutral]), view: id(1)).0
        XCTAssertGreaterThan(neutral.x, 0.05)
        XCTAssertEqual(omitted.x, neutral.x, accuracy: 0.001)
        let haze = try XCTUnwrap(SceneAtmosphere(linearHazeColor: [0.1, 0.2, 0.4],
                                                extinctionPerMeter: 0.2, wetness: 0))
        let value = try snapshot(origin: origin, views: [first, second],
                                 atmospheres: [id(1): haze, id(5): .neutral])
        let hazy = try harness.render(value, view: id(1)).0
        let clear = try harness.render(value, view: id(5)).0
        let transmittance = try XCTUnwrap(haze.transmittance(distanceMeters: 3))
        for channel in 0..<3 {
            let expected = haze.linearHazeColor[channel] * (1 - transmittance) + neutral[channel] * transmittance
            XCTAssertEqual(hazy[channel], expected, accuracy: 0.003)
            XCTAssertEqual(clear[channel], neutral[channel], accuracy: 0.001)
        }
    }

    func testWaterFilmMatchesFresnelAndLeavesDryAndVerticalSurfacesAlone() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let origin = try XCTUnwrap(WorldPosition(meters: .zero))
        let camera = try view(1, origin: origin)
        let color: SIMD3<Float> = [0.3, 0.5, 0.8]
        func sample(_ harness: Harness, _ wet: Float, _ enabled: Bool) throws -> SIMD3<Float> {
            let sky = try XCTUnwrap(SceneAtmosphere(linearHazeColor: color, extinctionPerMeter: 0,
                                                     wetness: wet, reflectsWetSurfaces: enabled))
            return try harness.render(snapshot(origin: origin, views: [camera],
                atmospheres: [id(1): sky]), view: id(1)).0
        }
        let tilted = try Harness(device: device, normal: [0, 0.8, 0.6], pbr: true)
        XCTAssertEqual(try sample(tilted, 0, true), try sample(tilted, 0, false))
        let wall = try Harness(device: device, pbr: true)
        XCTAssertEqual(try sample(wall, 1, true), try sample(wall, 1, false))
        let base = try sample(tilted, 1, false)
        let result = try sample(tilted, 1, true)
        let fraction = Float(0.8 * (0.0204 + 0.9796 * pow(0.4, 5)))
        for channel in 0..<3 {
            let expected = base[channel] + fraction * (color[channel] - base[channel])
            XCTAssertEqual(result[channel], expected, accuracy: 0.0002)
        }
    }

    func testRainMaskMatchesEquivalentUniformWetnessOnlyWhenEnabled() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let origin = try XCTUnwrap(WorldPosition(meters: .zero))
        let camera = try view(1, origin: origin)
        let normal: SIMD3<Float> = [0, 0.8, 0.6]
        let plain = try Harness(device: device, normal: normal, pbr: true)
        for alpha: UInt8 in [0, 128, 255] {
            let mapped = try Harness(device: device, normal: normal, pbr: true, mask: alpha)
            for film in [true, false] {
                func sample(_ harness: Harness, _ wet: Float, _ enabled: Bool) throws -> SIMD3<Float> {
                    let sky = try XCTUnwrap(SceneAtmosphere(linearHazeColor: [0.3, 0.5, 0.8],
                        extinctionPerMeter: 0, wetness: wet, reflectsWetSurfaces: film,
                        usesHazeBackground: false, usesWetnessMask: enabled))
                    return try harness.render(snapshot(origin: origin, views: [camera],
                        atmospheres: [id(1): sky]), view: id(1)).0
                }
                let expected = try sample(plain, 0.75 * Float(alpha) / 255, false)
                let actual = try sample(mapped, 0.75, true)
                for channel in 0..<3 {
                    XCTAssertEqual(actual[channel], expected[channel], accuracy: 0.0002)
                }
                XCTAssertEqual(try sample(mapped, 0.75, false), try sample(plain, 0.75, true))
                XCTAssertEqual(try sample(mapped, 0, true), try sample(plain, 0, false))
                XCTAssertNotEqual(try sample(plain, 0, false), try sample(plain, 0.75, false))
            }
        }
    }

    func testRainVolumeBoundsAndSnapshotPayload() throws {
        let origin = try XCTUnwrap(WorldPosition(meters: .zero))
        let camera = try view(1, origin: origin)
        func rain(_ span: Double, phase: Float = 0, strength: Float = 1, count: Int = 1) -> SceneRainVolume? {
            SceneRainVolume(minimum: origin, maximum: WorldPosition(meters: [span, 2, 3])!,
                            phase: phase, intensity: strength, streaks: count)
        }
        XCTAssertEqual(try XCTUnwrap(rain(2, phase: 1)), try XCTUnwrap(rain(2)))
        XCTAssertNil(rain(-1))
        XCTAssertNil(rain(129))
        XCTAssertNil(rain(2, phase: .nan))
        XCTAssertNil(rain(2, strength: .infinity))
        XCTAssertNil(rain(2, count: 4097))
        XCTAssertNil(rain(2, count: 0))
        func scene(_ field: SceneRainVolume?, bytes: Int) -> RenderSceneSnapshot? {
            let limits = SceneRenderSnapshotBudget(maximumViews: 1, maximumInstances: 1,
                                                   maximumLogicalBytes: bytes)!
            return RenderSceneSnapshot(frameIdentifier: 1, interpolationAlpha: 1, views: [camera],
                                       instances: [], budget: limits, localLights: nil, rain: field)
        }
        let valid = try XCTUnwrap(rain(2, count: 4096))
        let minimum = try XCTUnwrap(scene(nil, bytes: 8192)).logicalElementByteCount + MemoryLayout<SceneRainVolume>.stride
        XCTAssertNil(scene(valid, bytes: minimum - 1))
        XCTAssertNil(scene(try XCTUnwrap(rain(110)), bytes: minimum))
        XCTAssertNotNil(scene(valid, bytes: minimum))
    }

    func testDepthTestedRainRejectsOverBudgetAndRecovers() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let origin = try XCTUnwrap(WorldPosition(meters: .zero))
        let camera = try view(1, origin: origin)
        func budget(_ draws: Int) throws -> SceneSnapshotRendererBudget {
            try XCTUnwrap(SceneSnapshotRendererBudget(maximumMeshes: 1, maximumInstances: 1,
                maximumResourceBytes: 1 << 20, maximumTextures: 0, maximumDrawCalls: draws,
                maximumRainStreaks: 512))
        }
        func rain(_ z: Double, count: Int = 512, mask: UInt64 = 1) throws -> RenderSceneSnapshot {
            let field = try XCTUnwrap(SceneRainVolume(minimum: WorldPosition(meters: [-0.3,-0.3,z])!,
                maximum: WorldPosition(meters: [0.3,0.3,z+0.5])!, phase: 0.25,
                intensity: 1, streaks: count, visibilityMask: mask))
            return try snapshot(origin: origin, views: [camera], rain: field)
        }
        let limited = try Harness(device: device, budget: budget(1))
        XCTAssertThrowsError(try limited.render(rain(-2), view: id(1))) {
            XCTAssertEqual($0 as? SceneSnapshotRendererError, .tooManyDrawCalls(actual: 2, limit: 1))
        }
        let harness = try Harness(device: device, budget: budget(2))
        let dry = try harness.render(snapshot(origin: origin, views: [camera]), view: id(1)).0
        XCTAssertThrowsError(try harness.render(rain(-2, count: 513), view: id(1))) {
            XCTAssertEqual($0 as? SceneSnapshotRendererError, .invalidBudget)
        }
        XCTAssertEqual(try harness.render(rain(-4), view: id(1)).0, dry)
        XCTAssertEqual(try harness.render(rain(-2, mask: 2), view: id(1), layers: 1).0, dry)
        XCTAssertNotEqual(try harness.render(rain(-2), view: id(1)).0, dry)
    }

    func testRendererRejectsSubnormalEmitterRangeBeforeEncoding() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let origin = try XCTUnwrap(WorldPosition(meters: .zero))
        let camera = try view(1, origin: origin)
        let harness = try Harness(device: device)
        let tiny = try light(origin: origin, range: Float.leastNonzeroMagnitude)
        let value = try snapshot(origin: origin, views: [camera], lights: [tiny])
        XCTAssertThrowsError(try harness.render(value, view: id(1))) {
            XCTAssertEqual($0 as? SceneSnapshotRendererError, .invalidView)
        }
        let narrow = try XCTUnwrap(SceneSpotCone(direction: [0, 0, -1], innerCosine: 0.9,
                                                outerCosine: 0.8999995))
        let narrowValue = try snapshot(origin: origin, views: [camera], lights: [light(origin: origin, cone: narrow)])
        XCTAssertThrowsError(try harness.render(narrowValue, view: id(1))) {
            XCTAssertEqual($0 as? SceneSnapshotRendererError, .invalidView)
        }
    }
}
