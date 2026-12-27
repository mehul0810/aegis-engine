import AegisCore
@testable import AegisMetal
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
             metallic: Float = 0, roughness: Float = 0.9,
             mask: UInt8? = nil, coat: Float = 0, baseColor: SceneMesh.BaseColor? = nil,
             mappedNormal: Bool = false,
             budget: SceneSnapshotRendererBudget = .standard, library: Bundle? = nil) throws {
            let tangent = mappedNormal ? SIMD4<Float>(1, 0, 0, 1) : nil
            let vertices = [
                SceneMesh.Vertex(position: [-2, -2, 0], normal: normal, tangent: tangent),
                SceneMesh.Vertex(position: [2, -2, 0], normal: normal, tangent: tangent),
                SceneMesh.Vertex(position: [0, 2, 0], normal: normal, tangent: tangent)
            ]
            let map = try mask.map { alpha in
                try XCTUnwrap(SceneMesh.LinearTexture(width: 1, height: 1, rgba: [0, 255, 0, alpha]))
            }
            let normalMap = try mappedNormal
                ? XCTUnwrap(SceneMesh.LinearTexture(width: 1, height: 1, rgba: [128, 128, 255, 255]))
                : nil
            let mesh = try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0, 1, 2],
                                               linearColor: [0.5, 0.5, 0.5], baseColor: baseColor,
                                               metallicRoughness: pbr ? .init(metallic: metallic, roughness: roughness) : nil,
                                               metallicRoughnessMap: map, normalMap: normalMap, clearcoatFactor: coat,
                                               clearcoatRoughnessFactor: coat * 0.1))
            let meshes = [SceneRenderMesh(identifier: SceneRenderIdentifier(rawValue: 4)!, mesh: mesh)]
            if let library {
                renderer = try SceneSnapshotRenderer(device: device, color: .rgba16Float, meshes: meshes,
                    budget: budget, requiredShaderLibraryBundle: library)
            } else {
                renderer = try SceneSnapshotRenderer(device: device, color: .rgba16Float, meshes: meshes,
                    budget: budget)
            }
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

    private func view(_ identifier: UInt64, origin: WorldPosition, mask: UInt64 = .max,
                      orientation: SceneRenderOrientation = .identity,
                      probe: SceneDiffuseIrradianceProbe? = nil) throws -> SceneRenderView {
        let camera = SceneCameraPose(position: origin, orientation: orientation)
        let projection = try XCTUnwrap(ScenePerspectiveProjection(verticalFieldOfViewRadians: .pi / 3,
            aspectRatio: 1, nearPlaneMeters: 0.1, farPlaneMeters: 100))
        let key = try XCTUnwrap(SceneRenderDirectionalLight(directionTowardLight: [0, 0, 1],
                                                             linearColor: [1, 1, 1], intensity: 0))
        return try XCTUnwrap(SceneRenderView(identifier: id(identifier), previousCameraPose: camera,
            currentCameraPose: camera, projection: projection, worldOrigin: origin,
            maximumAxisOffsetMeters: 100, visibilityMask: mask, directionalLight: key,
            diffuseIrradianceProbe: probe))
    }

    func testPreintegratedMetalInterpolationAndSkyFallback() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let fixture = try Harness(device: device, pbr: true, metallic: 1)
        let origin = try XCTUnwrap(WorldPosition(meters: .zero))
        // A different ramp on each axis and their product distinguish row
        // and column order and require all four taps for off-center cells.
        let values: [SIMD3<Float>] = (0..<25).map { i in
            let x = Float(i % 5), y = Float(i / 5)
            return [x, y, x * y]
        }
        func patch(_ offset: SIMD2<Float>, normal: SIMD3<Float> = [0, 0, 1],
                   roughness: Float = 0.9, base: Float = 0.5) throws -> SceneSpecularResponse {
            try XCTUnwrap(SceneSpecularResponse(normal: normal, tangent: [1, 0, 0],
                baseColor: .init(repeating: base), roughness: roughness, center: -offset,
                halfExtent: [1, 1], radiance: values))
        }
        func pixel(_ response: SceneSpecularResponse?, at position: WorldPosition? = nil,
                   withSky: Bool = false) throws -> SIMD3<Float> {
            let p = position ?? origin
            let probe = try XCTUnwrap(SceneDiffuseIrradianceProbe(coefficients:
                Array(repeating: .zero, count: 9)))
            let camera = try view(1, origin: p, probe: withSky ? probe : nil).withSpecularResponse(response)
            let sky = try XCTUnwrap(SceneAtmosphere.Skylight(zenith: [1, 1, 1], ground: [1, 1, 1]))
            let atmosphere = try XCTUnwrap(SceneAtmosphere(linearHazeColor: .zero,
                extinctionPerMeter: 0, wetness: 0, reflectsWetSurfaces: false, usesHazeBackground: false,
                usesWetnessMask: false, skylight: sky))
            let blocker = try XCTUnwrap(SceneSunBlocker(minimum: XCTUnwrap(p.offset(by: [50, 50, 50])),
                                                        maximum: XCTUnwrap(p.offset(by: [51, 51, 51]))))
            let scene = try snapshot(origin: p, views: [camera],
                atmospheres: withSky ? [id(1): atmosphere] : [:], blockers: withSky ? [blocker] : [])
            return try fixture.render(scene, view: id(1)).0
        }
        let mirror = try Harness(device: device, pbr: true, metallic: 1, roughness: 0)
        let noGrid = try view(1, origin: origin)
        let mismatched = try noGrid.withSpecularResponse(patch(.zero, roughness: 0.05))
        let before = try mirror.render(snapshot(origin: origin, views: [noGrid]), view: id(1)).0
        XCTAssertEqual(try mirror.render(snapshot(origin: origin, views: [mismatched]), view: id(1)).0, before)
        let baseline = try pixel(nil)
        let sky = try pixel(nil, withSky: true)
        XCTAssertNotEqual(sky, baseline)
        let center = try patch(.zero)
        XCTAssertEqual(try pixel(center), [2, 2, 4])
        let offset = try patch([0.25, -0.125])
        for p in [origin, try XCTUnwrap(WorldPosition(meters: [1e12, -1e12, 1e12]))] {
            XCTAssertEqual(try pixel(offset, at: p, withSky: true), [2.5, 1.75, 4.375])
        }
        XCTAssertEqual(try pixel(patch([1, 0])), baseline)
        XCTAssertEqual(try pixel(patch([-1.5, 0]), withSky: true), sky)
        XCTAssertEqual(try pixel(patch(.zero, normal: [0, 1, 0])), baseline)
        XCTAssertEqual(try pixel(patch(.zero, roughness: 0.89)), baseline)
        XCTAssertEqual(try pixel(patch(.zero, base: 0.49)), baseline)
        let edge = try pixel(patch([0.875, 0]))
        XCTAssertEqual(edge.x, (3.75 + baseline.x) * 0.5, accuracy: 0.002)
        XCTAssertEqual(try pixel(center), [2, 2, 4])
    }

    func testSpecularResponseFollowsAllOptionalEnvironmentRows() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let origin = try XCTUnwrap(WorldPosition(meters: .zero))
        let data = Array(repeating: SIMD3<Float>(3, 4, 2), count: 25)
        let response = try XCTUnwrap(SceneSpecularResponse(normal: [0, 0, 1], tangent: [1, 0, 0],
            baseColor: .init(repeating: 0.5), roughness: 0.9, center: .zero,
            halfExtent: [1, 1], radiance: data))
        let probe = try XCTUnwrap(SceneDiffuseIrradianceProbe(coefficients: Array(repeating: .zero, count: 9)))
        let camera = try view(1, origin: origin, probe: probe).withSpecularResponse(response)
        let sky = try XCTUnwrap(SceneAtmosphere.Skylight(zenith: [1, 1, 1], ground: [1, 1, 1]))
        let atmosphere = try XCTUnwrap(SceneAtmosphere(linearHazeColor: .zero,
            extinctionPerMeter: 0, wetness: 0, reflectsWetSurfaces: false, usesHazeBackground: false,
            usesWetnessMask: false, skylight: sky))
        // Place all proxies out of reach. Culling is disabled for this binding.
        let low = try XCTUnwrap(origin.offset(by: [50, 50, 50]))
        let high = try XCTUnwrap(origin.offset(by: [51, 51, 51]))
        let lights = try (0..<SceneLocalLightSet.maximumLightsPerView).map { value in
            try XCTUnwrap(SceneLocalLight(identifier: id(UInt64(100 + value)), position: low,
                linearColor: [1, 1, 1], intensity: 2, rangeMeters: 1))
        }
        let panel = try XCTUnwrap(SceneBouncePanel(center: low, halfSizeMeters: [1, 1], albedo: .zero))
        let blocker = try XCTUnwrap(SceneSunBlocker(minimum: low, maximum: high, occludesLocalLights: true))
        let scene = try snapshot(origin: origin, views: [camera], lights: lights,
            atmospheres: [id(1): atmosphere], bouncePanels: .init(repeating: panel, count: SceneBouncePanel.maximumCount),
            blockers: .init(repeating: blocker, count: SceneSunBlocker.maximumCount))
        let payload = try SceneSnapshotEnvironment(snapshot: scene, view: camera, layerMask: .max, frustum: nil)
        XCTAssertEqual(payload.lightCount, 32)
        XCTAssertEqual(payload.byteCount, 3632)
        let fixture = try Harness(device: device, pbr: true, metallic: 1)
        XCTAssertEqual(try fixture.render(scene, view: id(1)).0, [3, 4, 2])
        // Reusing the same binding for an unlit view must not inherit the prior flags.
        let next = try snapshot(origin: origin, views: [view(1, origin: origin)])
        XCTAssertEqual(try fixture.render(next, view: id(1)).0, .zero)
        XCTAssertEqual(fixture.renderer.shaderLibrarySelection, .source)
        if let path = ProcessInfo.processInfo.environment["AEGIS_TEST_SNAPSHOT_BUNDLE"] {
            let binary = try Harness(device: device, pbr: true, metallic: 1, library: XCTUnwrap(Bundle(path: path)))
            XCTAssertEqual(binary.renderer.shaderLibrarySelection, .bundled)
            XCTAssertEqual(try binary.render(scene, view: id(1)).0, [3, 4, 2])
            XCTAssertEqual(try binary.render(next, view: id(1)).0, .zero)
        }
    }

    func testGenericPBRUsesPerViewDiffuseProbeAndKeepsNoProbeFallback() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let origin = try XCTUnwrap(WorldPosition(meters: .zero))
        var coefficients = [SIMD4<Float>](repeating: .zero, count: 9)
        let radiance = SIMD3<Float>(0.18, 0.32, 0.55)
        coefficients[0] = SIMD4(radiance * (2 * sqrt(Float.pi)), 0)
        // Exercise the z-direction basis term as well as the constant term.
        coefficients[2] = [0.12, 0.08, 0.04, 0]
        let probe = try XCTUnwrap(SceneDiffuseIrradianceProbe(coefficients: coefficients))
        let harness = try Harness(device: device, pbr: true)
        let noProbe = try XCTUnwrap(snapshot(origin: origin, views: [view(1, origin: origin)],
            atmospheres: [id(1): .neutral]))
        // Keep one far blocker in the payload so the shader reads the probe at
        // a nonzero packed offset without changing the center receiver's light.
        let farBlocker = try XCTUnwrap(SceneSunBlocker(
            minimum: XCTUnwrap(origin.offset(by: [50, 50, 50])),
            maximum: XCTUnwrap(origin.offset(by: [51, 51, 51]))))
        let withProbe = try XCTUnwrap(snapshot(origin: origin,
            views: [view(1, origin: origin, probe: probe)], atmospheres: [id(1): .neutral],
            blockers: [farBlocker]))
        let fallback = try harness.render(noProbe, view: id(1)).0
        let lit = try harness.render(withProbe, view: id(1)).0
        let expectedRadiance = try XCTUnwrap(probe.diffuseRadiance(normal: [0, 0, 1]))
            * SIMD3<Float>(repeating: 0.5 * 0.96)
        XCTAssertEqual(lit.x, expectedRadiance.x, accuracy: 0.004)
        XCTAssertEqual(lit.y, expectedRadiance.y, accuracy: 0.004)
        XCTAssertEqual(lit.z, expectedRadiance.z, accuracy: 0.004)
        XCTAssertGreaterThan(lit.x, fallback.x + 0.05)

        let sky = try XCTUnwrap(SceneAtmosphere.Skylight(zenith: [0.3, 0.5, 0.8], ground: [0.1, 0.2, 0.3]))
        let skyAtmosphere = try XCTUnwrap(SceneAtmosphere(linearHazeColor: .zero, extinctionPerMeter: 0,
            wetness: 0, reflectsWetSurfaces: false, usesHazeBackground: false, usesWetnessMask: false,
            skylight: sky))
        let withSky = try XCTUnwrap(snapshot(origin: origin,
            views: [view(1, origin: origin, probe: probe)], atmospheres: [id(1): skyAtmosphere],
            blockers: [farBlocker]))
        let litWithSky = try harness.render(withSky, view: id(1)).0
        let skyMean = (sky.zenith + sky.ground) * 0.5
        let expectedWithSky = expectedRadiance + skyMean * 0.04
        for channel in 0..<3 {
            XCTAssertEqual(litWithSky[channel], expectedWithSky[channel], accuracy: 0.004,
                           "The probe follows the optional sky rows in the packed environment")
        }
        XCTAssertEqual(try harness.render(noProbe, view: id(1)).0, fallback,
                       "The opt-out image remains repeatable after a probe submission")

        let metallic = try Harness(device: device, pbr: true, metallic: 1)
        let metalResult = try metallic.render(withProbe, view: id(1)).0
        let metalMagnitude = sqrt(metalResult.x * metalResult.x + metalResult.y * metalResult.y + metalResult.z * metalResult.z)
        XCTAssertLessThan(metalMagnitude, 0.01,
                          "A diffuse probe contributes no Lambertian response to a pure metal")

        let mapped = try Harness(device: device, pbr: true, coat: 0.2, mappedNormal: true)
        let mappedResult = try mapped.render(withProbe, view: id(1)).0
        let mappedExpected = expectedRadiance * 0.992
        for channel in 0..<3 {
            XCTAssertEqual(mappedResult[channel], mappedExpected[channel], accuracy: 0.004,
                           "Mapped normals and clearcoat retain the per-view diffuse response")
        }
    }

    func testGenericSnapshotViewsKeepTheirDiffuseProbesIndependent() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let origin = try XCTUnwrap(WorldPosition(meters: .zero))
        func probe(_ radiance: SIMD3<Float>) throws -> SceneDiffuseIrradianceProbe {
            var coefficients = [SIMD4<Float>](repeating: .zero, count: 9)
            coefficients[0] = SIMD4(radiance * (2 * sqrt(Float.pi)), 0)
            return try XCTUnwrap(SceneDiffuseIrradianceProbe(coefficients: coefficients))
        }
        let firstProbe = try probe([0.2, 0.4, 0.6])
        let secondProbe = try probe([0.7, 0.3, 0.1])
        let scene = try XCTUnwrap(snapshot(origin: origin, views: [
            view(1, origin: origin, probe: firstProbe),
            view(2, origin: origin, probe: secondProbe)
        ], atmospheres: [id(1): .neutral, id(2): .neutral]))
        let harness = try Harness(device: device, pbr: true)
        let first = try harness.render(scene, view: id(1)).0
        let second = try harness.render(scene, view: id(2)).0
        let firstExpected = try XCTUnwrap(firstProbe.diffuseRadiance(normal: [0, 0, 1])) * 0.5 * 0.96
        let secondExpected = try XCTUnwrap(secondProbe.diffuseRadiance(normal: [0, 0, 1])) * 0.5 * 0.96
        for channel in 0..<3 {
            XCTAssertEqual(first[channel], firstExpected[channel], accuracy: 0.004)
            XCTAssertEqual(second[channel], secondExpected[channel], accuracy: 0.004)
        }
        XCTAssertNotEqual(first, second)
    }

    private func light(origin: WorldPosition, z: Double = -2, range: Float = 4, mask: UInt64 = .max,
                       cone: SceneSpotCone? = nil) throws -> SceneLocalLight {
        try XCTUnwrap(SceneLocalLight(identifier: id(10), position: XCTUnwrap(origin.offset(by: [0, 0, z])),
            linearColor: [1, 0.7, 0.4], intensity: 2, rangeMeters: range,
            visibilityMask: mask, spotCone: cone))
    }

    private func snapshot(origin: WorldPosition, views: [SceneRenderView], lights: [SceneLocalLight] = [],
                          atmospheres: [SceneRenderIdentifier: SceneAtmosphere] = [:],
                          rain: SceneRainVolume? = nil, glazing: SceneGlazing? = nil,
                          bouncePanels: [SceneBouncePanel] = [], blockers: [SceneSunBlocker] = []) throws -> RenderSceneSnapshot {
        let pose = try XCTUnwrap(SceneRenderPose(position: XCTUnwrap(origin.offset(by: [0, 0, -3])),
                                                orientation: .identity))
        let instance = SceneRenderInstance(identifier: id(2), entityIdentifier: id(3), meshIdentifier: id(4),
                                           previousPose: pose, currentPose: pose)
        let budget = try XCTUnwrap(SceneRenderSnapshotBudget(maximumViews: 2, maximumInstances: 1,
                                                              maximumLogicalBytes: 1_048_576))
        return try XCTUnwrap(RenderSceneSnapshot(frameIdentifier: 1, interpolationAlpha: 1, views: views,
            instances: [instance], budget: budget, localLights: SceneLocalLightSet(lights), atmospheres: atmospheres, rain: rain, glazing: glazing, bouncePanels: bouncePanels, sunBlockers: blockers))
    }

    func testLegacySunBlockerDoesNotShadowLocalLights() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let origin = try XCTUnwrap(WorldPosition(meters: .zero))
        let camera = try view(1, origin: origin)
        let box = try XCTUnwrap(SceneSunBlocker(minimum: XCTUnwrap(origin.offset(by: [-0.2, -0.2, -2.6])),
                                                maximum: XCTUnwrap(origin.offset(by: [0.2, 0.2, -2.4]))))
        for pbr in [false, true] {
            let harness = try Harness(device: device, pbr: pbr)
            let unblocked = try harness.render(snapshot(origin: origin, views: [camera],
                lights: [light(origin: origin)], atmospheres: [id(1): .neutral]), view: id(1)).0
            let legacy = try harness.render(snapshot(origin: origin, views: [camera],
                lights: [light(origin: origin)], atmospheres: [id(1): .neutral], blockers: [box]), view: id(1)).0
            XCTAssertEqual(legacy, unblocked)
        }
    }

    func testOptInLocalLightBoxesMatchFiniteSegmentControls() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        // Independent double-precision segment reference. Boundary-only contact
        // and a receiver already inside a proxy are intentionally unshadowed.
        func blocked(_ low: SIMD3<Double>, _ high: SIMD3<Double>) -> Bool {
            let start = SIMD3<Double>(0, 0, -3), end = SIMD3<Double>(0, 0, -2)
            if (0..<3).allSatisfy({ low[$0] <= start[$0] && start[$0] <= high[$0] }) { return false }
            var interval = 0.0...1.0
            for axis in 0..<3 {
                let d = end[axis] - start[axis]
                if d == 0 {
                    if start[axis] <= low[axis] || start[axis] >= high[axis] { return false }
                } else {
                    let a = (low[axis] - start[axis]) / d, b = (high[axis] - start[axis]) / d
                    let lower = max(interval.lowerBound, min(a, b))
                    let upper = min(interval.upperBound, max(a, b))
                    if lower >= upper { return false }
                    interval = lower...upper
                }
            }
            return interval.lowerBound > 0.001 && interval.lowerBound < 0.999
        }
        let cases: [(SIMD3<Double>, SIMD3<Double>)] = [
            ([-0.2,-0.2,-2.6], [0.2,0.2,-2.4]), // between
            ([-0.2,-0.2,-1.7], [0.2,0.2,-1.5]), // beyond lamp
            ([-0.2,-0.2,-3.6], [0.2,0.2,-3.4]), // behind receiver
            ([-0.2,-0.2,-2.1], [0.2,0.2,-1.9]), // emitter inside
            ([-0.2,-0.2,-2.9995], [0.2,0.2,-2.8]), // entry within self-shadow bias
            ([0.3,-0.2,-2.6], [0.5,0.2,-2.4]), // parallel and outside
            ([0,-0.2,-2.6], [0.2,0.2,-2.4]), // parallel grazing
            ([-0.2,-0.2,-3.1], [0.2,0.2,-2.9]) // receiver inside
        ]
        let cone = try XCTUnwrap(SceneSpotCone(direction: [0,0,-1], innerCosine: 0.98, outerCosine: 0.9))
        let away = try XCTUnwrap(SceneSpotCone(direction: [0,0,1], innerCosine: 0.98, outerCosine: 0.9))
        for displacement in [0.0, 1e12] {
            let origin = try XCTUnwrap(WorldPosition(meters: [displacement, 0, -displacement]))
            let camera = try view(1, origin: origin, mask: 1)
            for pbr in [false, true] {
                let harness = try Harness(device: device, pbr: pbr)
                for spot in [nil, cone] {
                    let emitter = try light(origin: origin, mask: 1, cone: spot)
                    let lit = try harness.render(snapshot(origin: origin, views: [camera], lights: [emitter],
                        atmospheres: [id(1): .neutral]), view: id(1)).0
                    let dark = try harness.render(snapshot(origin: origin, views: [camera],
                        atmospheres: [id(1): .neutral]), view: id(1)).0
                    XCTAssertGreaterThan(lit.x, dark.x + 0.01)
                    for (low, high) in cases {
                        let box = try XCTUnwrap(SceneSunBlocker(minimum: XCTUnwrap(origin.offset(by: low)),
                            maximum: XCTUnwrap(origin.offset(by: high)), visibilityMask: 1, occludesLocalLights: true))
                        let result = try harness.render(snapshot(origin: origin, views: [camera], lights: [emitter],
                            atmospheres: [id(1): .neutral], blockers: [box]), view: id(1)).0
                        let expected = blocked(low, high) ? dark : lit
                        for c in 0..<3 { XCTAssertEqual(result[c], expected[c], accuracy: 0.002, "pbr=\(pbr) box=\(low)") }
                    }
                    let filtered = try XCTUnwrap(SceneSunBlocker(minimum: XCTUnwrap(origin.offset(by: cases[0].0)),
                        maximum: XCTUnwrap(origin.offset(by: cases[0].1)), visibilityMask: 2, occludesLocalLights: true))
                    let ignored = try harness.render(snapshot(origin: origin, views: [camera], lights: [emitter],
                        atmospheres: [id(1): .neutral], blockers: [filtered]), view: id(1)).0
                    for c in 0..<3 { XCTAssertEqual(ignored[c], lit[c], accuracy: 0.002) }
                    XCTAssertEqual(try harness.render(snapshot(origin: origin, views: [camera], lights: [emitter],
                        atmospheres: [id(1): .neutral]), view: id(1)).0, lit)
                }
                let wrongWay = try harness.render(snapshot(origin: origin, views: [camera],
                    lights: [light(origin: origin, mask: 1, cone: away)], atmospheres: [id(1): .neutral]), view: id(1)).0
                let noLight = try harness.render(snapshot(origin: origin, views: [camera],
                    atmospheres: [id(1): .neutral]), view: id(1)).0
                for c in 0..<3 { XCTAssertEqual(wrongWay[c], noLight[c], accuracy: 0.002) }
            }
        }
    }

    func testLocalLightObliqueSegmentsAndLayerFiltering() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let origin = try XCTUnwrap(WorldPosition(meters: .zero))
        let camera = try view(1, origin: origin, mask: 3)
        for pbr in [false, true] {
            let harness = try Harness(device: device, pbr: pbr)
            let dark = try harness.render(snapshot(origin: origin, views: [camera],
                atmospheres: [id(1): .neutral]), view: id(1)).0
            for sign in [-1.0, 1.0] {
                let end = SIMD3<Double>(sign * 0.6, sign * 0.4, -2)
                let emitter = try XCTUnwrap(SceneLocalLight(identifier: id(10),
                    position: XCTUnwrap(origin.offset(by: end)), linearColor: [1, 0.7, 0.4],
                    intensity: 2, rangeMeters: 4, visibilityMask: 3))
                // Analytic midpoint of the receiver-to-emitter segment; the box
                // surrounds it in all three axes for both signs.
                let midpoint = SIMD3<Double>(end.x / 2, end.y / 2, -2.5)
                let box = try XCTUnwrap(SceneSunBlocker(
                    minimum: XCTUnwrap(origin.offset(by: midpoint - SIMD3(repeating: 0.1))),
                    maximum: XCTUnwrap(origin.offset(by: midpoint + SIMD3(repeating: 0.1))),
                    visibilityMask: 2, occludesLocalLights: true))
                let scene = try snapshot(origin: origin, views: [camera], lights: [emitter],
                    atmospheres: [id(1): .neutral], blockers: [box])
                let lit = try harness.render(scene, view: id(1), layers: 1).0
                let shadowed = try harness.render(scene, view: id(1), layers: 2).0
                XCTAssertGreaterThan(lit.x, dark.x + 0.01)
                for component in 0..<3 {
                    XCTAssertEqual(shadowed[component], dark[component], accuracy: 0.002)
                }
            }
        }
    }

    func testLocalLightMaskTracksFilteredBoxIndicesAndRecovery() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let origin = try XCTUnwrap(WorldPosition(meters: .zero))
        let camera = try view(1, origin: origin, mask: 1)
        func box(_ local: Bool, _ mask: UInt64 = 1, far: Bool = false) throws -> SceneSunBlocker {
            let x = far ? 200.0 : 0.0
            return try XCTUnwrap(SceneSunBlocker(minimum: WorldPosition(meters: [x-0.2,-0.2,-2.6])!,
                maximum: WorldPosition(meters: [x+0.2,0.2,-2.4])!, visibilityMask: mask,
                occludesLocalLights: local))
        }
        for pbr in [false, true] {
            let harness = try Harness(device: device, pbr: pbr)
            let emitter = try light(origin: origin, mask: 1)
            func image(_ boxes: [SceneSunBlocker]) throws -> SIMD3<Float> {
                try harness.render(snapshot(origin: origin, views: [camera], lights: [emitter],
                    atmospheres: [id(1): .neutral], blockers: boxes), view: id(1)).0
            }
            let lit = try image([])
            let dark = try harness.render(snapshot(origin: origin, views: [camera],
                atmospheres: [id(1): .neutral]), view: id(1)).0
            let inactive = try box(false), active = try box(true)
            XCTAssertEqual(try image(Array(repeating: inactive, count: 16)), lit)
            XCTAssertEqual(try image(Array(repeating: inactive, count: 15) + [active]), dark)
            XCTAssertEqual(try image([active] + Array(repeating: inactive, count: 15)), dark)
            XCTAssertEqual(try image(Array(repeating: active, count: 16)), dark)
            let offRay = try XCTUnwrap(SceneSunBlocker(minimum: WorldPosition(meters: [0.4,-0.2,-2.6])!,
                maximum: WorldPosition(meters: [0.8,0.2,-2.4])!, occludesLocalLights: true))
            XCTAssertEqual(try image([offRay, inactive]), lit)
            XCTAssertEqual(try image([offRay, inactive, active]), dark)
            // Filtering a leading box changes the packed index of the last one.
            XCTAssertEqual(try image([box(false, 2)] + Array(repeating: inactive, count: 14) + [active]), dark)
            XCTAssertEqual(try image(Array(repeating: inactive, count: 15) + [box(true, 2)]), lit)
            XCTAssertThrowsError(try image([box(false, 1, far: true), active])) {
                XCTAssertEqual($0 as? SceneSnapshotRendererError, .invalidView)
            }
            XCTAssertEqual(try image([box(false, 2, far: true), active]), dark)
            XCTAssertEqual(try image([]), lit)
        }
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

    func testTexturedSkyFiltersSubpixelGrainAndRestoresLegacy() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let origin = try XCTUnwrap(WorldPosition(meters: .zero))
        let camera = try view(1, origin: origin)
        let white = try XCTUnwrap(SceneMesh.BaseColor(width:1, height:1, rgba:[255,255,255,255]))
        let harness = try Harness(device: device, baseColor: white)
        let sky = try XCTUnwrap(SceneAtmosphere.Skylight(zenith: [1,1,1], ground: .zero))
        let atmosphere = try XCTUnwrap(SceneAtmosphere(linearHazeColor: .zero, extinctionPerMeter: 0,
            wetness: 0, reflectsWetSurfaces: false, usesHazeBackground: false, usesWetnessMask: false, skylight: sky))
        let plain = try snapshot(origin: origin, views: [camera])
        let filtered = try snapshot(origin: origin, views: [camera], atmospheres: [id(1): atmosphere])
        let baseline = try harness.render(plain, view:id(1)).0
        let rgb = try harness.render(filtered, view:id(1)).0
        // A center pixel spans many grain cells. Zero direct light leaves
        // only the white texture, half tint, ambient term and mean gain.
        for i in 0..<3 { XCTAssertEqual(rgb[i], 0.5 * 0.4 * 0.985, accuracy:0.001) }
        XCTAssertNotEqual(baseline, rgb)
        XCTAssertEqual(try harness.render(plain, view:id(1)).0, baseline)
    }

    func testSnapshotSkylightUsesFilteredOffsetsAndRestoresFallback() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let origin = try XCTUnwrap(WorldPosition(meters: .zero))
        let camera = try view(1, origin: origin)
        let harness = try Harness(device: device, pbr: true, mask: 0)
        let sky = try XCTUnwrap(SceneAtmosphere.Skylight(zenith: [1,0.6,0.2], ground: [0,0.2,0.4]))
        let atmosphere = try XCTUnwrap(SceneAtmosphere(linearHazeColor: .zero, extinctionPerMeter: 0,
            wetness: 1, reflectsWetSurfaces: true, usesHazeBackground: false, usesWetnessMask: true, skylight: sky))
        let panel = try XCTUnwrap(SceneBouncePanel(center: origin, halfSizeMeters: [1,1], albedo: .zero))
        let box = try XCTUnwrap(SceneSunBlocker(minimum: XCTUnwrap(origin.offset(by: [2,2,2])),
                                               maximum: XCTUnwrap(origin.offset(by: [3,3,3]))))
        let base = try snapshot(origin: origin, views: [camera])
        let before = try harness.render(base, view: id(1)).0
        let budget = try XCTUnwrap(SceneRenderSnapshotBudget(maximumViews: 1, maximumInstances: 1,
                                                            maximumLogicalBytes: 65536))
        let lit = try XCTUnwrap(RenderSceneSnapshot(frameIdentifier: 2, interpolationAlpha: 1, views: [camera],
            instances: base.instances, budget: budget, localLights: nil, atmospheres: [id(1): atmosphere],
            rain: nil, glazing: nil, bouncePanels: Array(repeating: panel, count: SceneBouncePanel.maximumCount),
            sunBlockers: Array(repeating: box, count: SceneSunBlocker.maximumCount), rasterPanes: []))
        let rgb = try harness.render(lit, view: id(1)).0
        // Vertical surface seen at normal incidence. Both lobes see the mean sky.
        let expected = SIMD3<Float>(0.5,0.4,0.3) * (0.5 * 0.96 + 0.04)
        for channel in 0..<3 { XCTAssertEqual(rgb[channel], expected[channel], accuracy: 0.002) }
        XCTAssertNotEqual(before, rgb)
        let roof = try XCTUnwrap(SceneSunBlocker(minimum: XCTUnwrap(origin.offset(by: [-4,1,-7])),
                                                maximum: XCTUnwrap(origin.offset(by: [4,1.2,1]))))
        let covered = try XCTUnwrap(RenderSceneSnapshot(frameIdentifier: 3, interpolationAlpha: 1, views: [camera],
            instances: base.instances, budget: budget, localLights: nil, atmospheres: [id(1): atmosphere],
            rain: nil, glazing: nil, bouncePanels: [], sunBlockers: [roof], rasterPanes: []))
        let shade = try harness.render(covered, view: id(1)).0
        XCTAssertGreaterThan(shade.x, 0)
        XCTAssertLessThan(shade.x, rgb.x * 0.5)
        let localRoof = try XCTUnwrap(SceneSunBlocker(minimum: roof.minimum, maximum: roof.maximum,
                                                       occludesLocalLights: true))
        let localCovered = try XCTUnwrap(RenderSceneSnapshot(frameIdentifier: 4, interpolationAlpha: 1, views: [camera],
            instances: base.instances, budget: budget, localLights: nil, atmospheres: [id(1): atmosphere],
            rain: nil, glazing: nil, bouncePanels: [], sunBlockers: [localRoof], rasterPanes: []))
        XCTAssertEqual(try harness.render(localCovered, view: id(1)).0, shade)
        XCTAssertEqual(try harness.render(base, view: id(1)).0, before)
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

    func testBouncePanelBoundsAndPayload() throws {
        let origin = try XCTUnwrap(WorldPosition(meters: .zero))
        let camera = try view(1, origin: origin)
        XCTAssertNil(SceneBouncePanel(center: origin, halfSizeMeters: [.nan,1], albedo: .zero))
        XCTAssertNil(SceneBouncePanel(center: origin, halfSizeMeters: [1,0], albedo: .zero))
        XCTAssertNil(SceneBouncePanel(center: origin, halfSizeMeters: [1,1], albedo: [1,2,0]))
        func panel(_ x: Double) throws -> SceneBouncePanel {
            try XCTUnwrap(SceneBouncePanel(center: XCTUnwrap(origin.offset(by: [x,0,0])),
                                          halfSizeMeters: [1,1], albedo: [1,1,1]))
        }
        func make(_ panels: [SceneBouncePanel], bytes: Int = 8192) throws -> RenderSceneSnapshot? {
            let limits = try XCTUnwrap(SceneRenderSnapshotBudget(maximumViews: 1, maximumInstances: 0,
                                                                  maximumLogicalBytes: bytes))
            return RenderSceneSnapshot(frameIdentifier: 1, interpolationAlpha: 1, views: [camera],
                instances: [], budget: limits, localLights: nil, rain: nil, glazing: nil, bouncePanels: panels)
        }
        let inputs = Array(repeating: try panel(99), count: 12)
        let required = try XCTUnwrap(make([])).logicalElementByteCount + 12 * MemoryLayout<SceneBouncePanel>.stride
        XCTAssertNotNil(try make(inputs, bytes: required))
        XCTAssertNil(try make(inputs, bytes: required-1))
        XCTAssertNil(try make(inputs + [panel(0)]))
        XCTAssertNil(try make([panel(99.5)]))
    }

    func testPanelDirectionalExposureIsBoundedAndDefaultsToZero() throws {
        let center = try XCTUnwrap(WorldPosition(meters: .zero))
        let legacy = try XCTUnwrap(SceneBouncePanel(center: center, halfSizeMeters: [1,1], albedo: [1,1,1]))
        XCTAssertEqual(legacy.directionalExposure, 0)
        for bad: Float in [-0.01,1.01,.nan,.infinity] {
            XCTAssertNil(SceneBouncePanel(center: center, halfSizeMeters: [1,1], albedo: [1,1,1],
                                          directionalExposure: bad))
        }
    }

    func testPanelDirectionalBounceHasCosineFalloffAndRejectsBacklight() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let harness = try Harness(device: device, normal: [0,0.8,0.6], pbr: true)
        let origin = try XCTUnwrap(WorldPosition(meters: .zero))
        let base = try view(1, origin: origin)
        let center = try XCTUnwrap(WorldPosition(meters: [0,1.92,-3.56]))
        func sample(_ z: Float, _ exposure: Float) throws -> SIMD3<Float> {
            let sun = try XCTUnwrap(SceneRenderDirectionalLight(directionTowardLight: [4,0,z],
                linearColor: [1,1,1], intensity: 2))
            let camera = try XCTUnwrap(SceneRenderView(identifier: id(1),
                previousCameraPose: base.previousCameraPose, currentCameraPose: base.currentCameraPose,
                projection: base.projection, worldOrigin: origin, maximumAxisOffsetMeters: 100, directionalLight: sun))
            let panel = try XCTUnwrap(SceneBouncePanel(center: center, halfSizeMeters: [0.5,0.5],
                albedo: [1,0,0], directionalExposure: exposure))
            let scene = try snapshot(origin: origin, views: [camera], bouncePanels: [panel])
            return try harness.render(scene, view: id(1)).0
        }
        let off = try sample(3, 0)
        let change = try sample(3, 0.5) - off
        let d2: Float = 1.42*1.42 + 0.56*0.56
        let weight: Float = (1.42*0.8 - 0.56*0.6) * 0.56 / d2 / (1 + Float.pi*d2)
        XCTAssertEqual(change.x, 0.5 * weight * (0.6 / Float.pi), accuracy: 0.0003)
        XCTAssertEqual(change.y, 0, accuracy: 0.0001)
        XCTAssertEqual(change.z, 0, accuracy: 0.0001)
        XCTAssertEqual(try sample(-3, 1), try sample(-3, 0))
        XCTAssertEqual(try sample(3, 0), off)
    }

    func testDryClearcoatReflectsDarkPanelAndRecovers() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let origin = try XCTUnwrap(WorldPosition(meters: .zero))
        let camera = try view(1, origin: origin)
        let sky = try XCTUnwrap(SceneAtmosphere.Skylight(zenith: [1,1,1], ground: [1,1,1]))
        let air = try XCTUnwrap(SceneAtmosphere(linearHazeColor: .zero, extinctionPerMeter: 0,
            wetness: 0, reflectsWetSurfaces: false, usesHazeBackground: false, usesWetnessMask: false, skylight: sky))
        let panel = try XCTUnwrap(SceneBouncePanel(center: XCTUnwrap(WorldPosition(meters: [0,1.92,-3.56])),
                                                  halfSizeMeters: [0.5,0.5], albedo: .zero))
        for coat: Float in [0,1] {
            let harness = try Harness(device: device, normal: [0,0.8,0.6], pbr: true, coat: coat)
            func pixel(_ panels: [SceneBouncePanel]) throws -> Float {
                let frame = try snapshot(origin: origin, views: [camera], atmospheres: [id(1):air], bouncePanels: panels)
                return try harness.render(frame, view: id(1)).0.x
            }
            let baseline = try pixel([])
            let loss = try baseline - pixel([panel])
            XCTAssertEqual(loss, coat * (0.04 + 0.96 * pow(Float(0.4),5)), accuracy: 0.003)
            XCTAssertEqual(try pixel([]), baseline)
        }
    }

    func testOneBounceLightAndReflectedSkyReplacement() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let harness = try Harness(device: device, normal: [0,0.8,0.6], pbr: true, mask: 255)
        let origin = try XCTUnwrap(WorldPosition(meters: .zero))
        let camera = try view(1, origin: origin)
        // The central reflected ray is (0,0.96,-0.28). It hits the panel at two metres.
        let center = try XCTUnwrap(WorldPosition(meters: [0,1.92,-3.56]))
        let red = try XCTUnwrap(SceneBouncePanel(center: center, halfSizeMeters: [0.5,0.5], albedo: [1,0,0]))
        let dark = try XCTUnwrap(SceneBouncePanel(center: center, halfSizeMeters: [0.5,0.5], albedo: .zero))
        let lamp = try XCTUnwrap(SceneLocalLight(identifier: id(10), position: XCTUnwrap(center.offset(by: [0,0,1])),
                                                linearColor: [1,1,1], intensity: 4, rangeMeters: 4))
        func sample(_ panels: [SceneBouncePanel], wet: Float = 0, lit: Bool = false) throws -> SIMD3<Float> {
            let sky = try XCTUnwrap(SceneAtmosphere(linearHazeColor: [0,0,1], extinctionPerMeter: 0,
                wetness: wet, reflectsWetSurfaces: true, usesHazeBackground: false, usesWetnessMask: true))
            let frame = try snapshot(origin: origin, views: [camera], lights: lit ? [lamp] : [],
                                     atmospheres: [id(1): sky], bouncePanels: panels)
            return try harness.render(frame, view: id(1)).0
        }
        let off = try sample([])
        XCTAssertEqual(try sample([red]), off)
        let change = try sample([red], lit: true) - sample([], lit: true)
        let d2: Float = 1.42*1.42 + 0.56*0.56
        let weight: Float = (1.42*0.8 - 0.56*0.6) * 0.56 / d2 / (1 + Float.pi*d2)
        let radiance: Float = 2 * (15.0/16) * (15.0/16) / Float.pi
        XCTAssertEqual(change.x, 0.5 * weight * radiance, accuracy: 0.0005)
        XCTAssertEqual(change.y, 0, accuracy: 0.0001)
        let loss = try sample([], wet: 1) - sample([dark], wet: 1)
        XCTAssertEqual(loss.z, 0.8 * (0.0204 + 0.9796 * pow(Float(0.4),5)), accuracy: 0.0002)
        // A nearer half-covered black edge must not leak sky through the
        // fully covered dark surface behind it, regardless of input order.
        let edge = try XCTUnwrap(SceneBouncePanel(center: WorldPosition(meters: [0.5,0.96,-3.28])!,
                                                 halfSizeMeters: [0.5,0.5], albedo: .zero))
        let mixed = try sample([edge,red], wet: 1, lit: true)
        XCTAssertEqual(mixed, try sample([red,edge], wet: 1, lit: true))
        XCTAssertLessThan(mixed.x, try sample([red], wet: 1, lit: true).x)
        let behind = try sample([dark], wet: 1)
        XCTAssertEqual(try sample([edge,dark], wet: 1), behind)
        XCTAssertEqual(try sample([dark,edge], wet: 1), behind)
        XCTAssertEqual(try sample([]), off)
    }

    func testInsideGlazingReflectsClosestPanelAndRecovers() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let origin = try XCTUnwrap(WorldPosition(meters: .zero))
        let camera = try view(1, origin: origin, orientation: XCTUnwrap(SceneRenderOrientation(xyzw: [0,1,0,0])))
        let harness = try Harness(device: device, budget: XCTUnwrap(SceneSnapshotRendererBudget(maximumMeshes: 1,
            maximumInstances: 1, maximumResourceBytes: 1 << 20, maximumTextures: 0,
            maximumDrawCalls: 2, maximumRainStreaks: 0, allowsGlazing: true)))
        let sky = try XCTUnwrap(SceneAtmosphere.Skylight(zenith: [1,1,1], ground: .zero))
        let air = try XCTUnwrap(SceneAtmosphere(linearHazeColor: .zero, extinctionPerMeter: 0,
            wetness: 0, reflectsWetSurfaces: false, usesHazeBackground: false, usesWetnessMask: false, skylight: sky))
        let pane = try XCTUnwrap(SceneGlazing(minimum: WorldPosition(meters: [-1,-1,2])!,
            maximum: WorldPosition(meters: [1,1,2])!, absorption: 0.1, upper: .zero, lower: .zero))
        let red = try XCTUnwrap(SceneBouncePanel(center: WorldPosition(meters: [0,0,-2])!,
                                                 halfSizeMeters: [1,1], albedo: [1,0,0]))
        let dark = try XCTUnwrap(SceneBouncePanel(center: WorldPosition(meters: [0,0,-1])!,
                                                  halfSizeMeters: [1,1], albedo: .zero))
        let lamp = try light(origin: origin, z: 0)
        func pixel(_ panels: [SceneBouncePanel]) throws -> SIMD3<Float> {
            let frame = try snapshot(origin: origin, views: [camera], lights: [lamp],
                                     atmospheres: [id(1):air], glazing: pane, bouncePanels: panels)
            return try harness.render(frame, view: id(1)).0
        }
        let blank = try pixel([])
        XCTAssertGreaterThan(try pixel([red]).x, blank.x)
        XCTAssertEqual(try pixel([red,dark]), blank)
        XCTAssertEqual(try pixel([dark,red]), blank)
        XCTAssertEqual(try pixel([]), blank)
    }

    func testSheetTransmissionDepthOpeningAndRecovery() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let origin = try XCTUnwrap(WorldPosition(meters: .zero))
        let camera = try view(1, origin: origin)
        func sheet(_ z: Double, gap: Float = 0, absorption: Float = 0.25) -> SceneGlazing? {
            SceneGlazing(minimum: WorldPosition(meters: [-1,-1,z])!, maximum: WorldPosition(meters: [1,1,z])!,
                         openingFraction: gap, absorption: absorption, upper: [2,1,0], lower: [2,1,0])
        }
        XCTAssertNil(sheet(-2, gap: 1))
        XCTAssertNil(sheet(-2, absorption: .nan))
        func scene(_ z: Double, gap: Float = 0) throws -> RenderSceneSnapshot {
            try snapshot(origin: origin, views: [camera], glazing: XCTUnwrap(sheet(z, gap: gap)))
        }
        func harness(_ draws: Int) throws -> Harness {
            try Harness(device: device, budget: XCTUnwrap(SceneSnapshotRendererBudget(maximumMeshes: 1,
                maximumInstances: 1, maximumResourceBytes: 1 << 20, maximumTextures: 0,
                maximumDrawCalls: draws, maximumRainStreaks: 1, allowsGlazing: true)))
        }
        let plain = try snapshot(origin: origin, views: [camera])
        let limited = try harness(1)
        XCTAssertThrowsError(try limited.render(scene(-2), view: id(1))) {
            XCTAssertEqual($0 as? SceneSnapshotRendererError, .tooManyDrawCalls(actual: 2, limit: 1))
        }
        let base = try limited.render(plain, view: id(1)).0
        let full = try harness(2)
        let rain = try XCTUnwrap(SceneRainVolume(minimum: WorldPosition(meters: [-1,0,-1.5])!,
            maximum: WorldPosition(meters: [1,1,-1])!, phase: 0, intensity: 1, streaks: 1))
        let combined = try snapshot(origin: origin, views: [camera], rain: rain, glazing: sheet(-2))
        XCTAssertThrowsError(try full.render(combined, view: id(1))) {
            XCTAssertEqual($0 as? SceneSnapshotRendererError, .tooManyDrawCalls(actual: 3, limit: 2))
        }
        XCTAssertEqual(try full.render(scene(-4), view: id(1)).0, base)
        XCTAssertEqual(try full.render(scene(-2, gap: 0.4), view: id(1)).0, base)
        let front = try full.render(scene(-2), view: id(1)).0
        // Two dielectric interfaces at normal incidence. The sheet absorbs 25% of transmitted light.
        let reflectance: Float = 2 * 0.04 / 1.04
        let expected = SIMD3<Float>(2,1,0) * reflectance + base * ((1 - reflectance) * 0.75)
        for i in 0..<3 { XCTAssertEqual(front[i], expected[i], accuracy: 0.002) }
        let panel = try XCTUnwrap(SceneLightPanel(plane: .xy, halfSizeMeters: [0.5,0.5]))
        func reflected(_ face: SceneLightPanel?) throws -> SIMD3<Float> {
            let lamp = try XCTUnwrap(SceneLocalLight(identifier: id(10), position: WorldPosition(meters: [0,0,-1])!,
                linearColor: [1,0,0], intensity: 1, rangeMeters: 4, reflectionPanel: face))
            return try full.render(snapshot(origin: origin, views: [camera], lights: [lamp], glazing: sheet(-2)), view: id(1)).0
        }
        let delta = try reflected(panel) - reflected(nil)
        XCTAssertEqual(delta.x, reflectance * (15.0/16) * (15.0/16), accuracy: 0.002)
        XCTAssertEqual(delta.y, 0, accuracy: 0.002)
        XCTAssertEqual(try full.render(plain, view: id(1)).0, base)
    }

    func testReflectedSkyUsesBlockerSilhouetteAndRestoresClearPane() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let origin = try XCTUnwrap(WorldPosition(meters: .zero))
        let camera = try view(1, origin: origin)
        let harness = try Harness(device: device, budget: XCTUnwrap(SceneSnapshotRendererBudget(maximumMeshes: 1,
            maximumInstances: 1, maximumResourceBytes: 1 << 20, maximumTextures: 0,
            maximumDrawCalls: 2, maximumRainStreaks: 1, allowsGlazing: true)))
        let sky = try XCTUnwrap(SceneAtmosphere.Skylight(zenith: [1,1,1], ground: .zero))
        let atmosphere = try XCTUnwrap(SceneAtmosphere(linearHazeColor: .zero, extinctionPerMeter: 0,
            wetness: 0, reflectsWetSurfaces: false, usesHazeBackground: false, usesWetnessMask: false, skylight: sky))
        let sheet = try XCTUnwrap(SceneGlazing(minimum: WorldPosition(meters: [-1,-1,-2])!,
            maximum: WorldPosition(meters: [1,1,-2])!, absorption: 0, upper: [1,1,1], lower: [1,1,1]))
        let budget = try XCTUnwrap(SceneRenderSnapshotBudget(maximumViews: 1, maximumInstances: 1,
                                                            maximumLogicalBytes: 65536))
        let panel = try XCTUnwrap(SceneBouncePanel(center: origin, halfSizeMeters: [1,1], albedo: .zero))
        func sample(_ left: Double, enabled: Bool = true, local: Bool = false) throws -> Float {
            let box = try XCTUnwrap(SceneSunBlocker(minimum: WorldPosition(meters: [left,-1,-1])!,
                                                   maximum: WorldPosition(meters: [1,1,-0.5])!,
                                                   occludesLocalLights: local))
            let scene = try XCTUnwrap(RenderSceneSnapshot(frameIdentifier: 1, interpolationAlpha: 1,
                views: [camera], instances: [], budget: budget, localLights: nil,
                atmospheres: enabled ? [id(1):atmosphere] : [:], rain: nil, glazing: sheet,
                bouncePanels: [panel], sunBlockers: [box], rasterPanes: []))
            return try harness.render(scene, view: id(1)).0.x
        }
        // The center ray is parallel to X and Y and meets the box one metre
        // from the glass. A 14 mm inset gives half of the 28 mm falloff.
        let clear = try sample(0.1)
        XCTAssertEqual(clear, 2*0.04/1.04, accuracy: 0.002)
        XCTAssertEqual(try sample(-1), clear*0.22, accuracy: 0.002)
        XCTAssertEqual(try sample(-1, local: true), try sample(-1))
        XCTAssertEqual(try sample(-0.014), clear*0.61, accuracy: 0.002)
        XCTAssertEqual(try sample(-1, enabled:false), clear)
        XCTAssertEqual(try sample(0.1), clear)
    }

    func testRainVolumeBoundsAndSnapshotPayload() throws {
        let origin = try XCTUnwrap(WorldPosition(meters: .zero))
        let camera = try view(1, origin: origin)
        func rain(_ span: Double, phase: Float = 0, strength: Float = 1, count: Int = 1) -> SceneRainVolume? {
            SceneRainVolume(minimum: origin, maximum: WorldPosition(meters: [span, 2, 3])!,
                            phase: phase, intensity: strength, streaks: count)
        }
        XCTAssertEqual(try XCTUnwrap(rain(2, phase: 1)), try XCTUnwrap(rain(2)))
        func windy(_ drift: SIMD2<Float>) -> SceneRainVolume? {
            SceneRainVolume(minimum: origin, maximum: WorldPosition(meters: [1,2,3])!,
                            phase: 0, intensity: 1, streaks: 1, driftMeters: drift)
        }
        XCTAssertEqual(windy(.zero), rain(1))
        XCTAssertNotNil(windy([-0.5, 1]))
        XCTAssertNil(windy([0.51, 0]))
        XCTAssertNil(windy([0, -1.01]))
        XCTAssertNil(windy([.nan, 0]))
        XCTAssertNil(windy([0, .infinity]))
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
        func rain(_ z: Double, count: Int = 512, mask: UInt64 = 1,
                  drift: SIMD2<Float> = .zero, phase: Float = 0.25) throws -> RenderSceneSnapshot {
            let field = try XCTUnwrap(SceneRainVolume(minimum: WorldPosition(meters: [-0.3,-0.3,z])!,
                maximum: WorldPosition(meters: [0.3,0.3,z+0.5])!, phase: phase,
                intensity: 1, streaks: count, visibilityMask: mask, driftMeters: drift))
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
        let vertical = try harness.render(rain(-2), view: id(1)).0
        XCTAssertNotEqual(vertical, dry)
        let drift = SIMD2<Float>(0.25, -0.2)
        let windy = try harness.render(rain(-2, drift: drift), view: id(1)).0
        XCTAssertNotEqual(windy, dry)
        XCTAssertNotEqual(windy, vertical)
        XCTAssertEqual(try harness.render(rain(-4, drift: drift), view: id(1)).0, dry)
        XCTAssertEqual(try harness.render(rain(-2, drift: drift, phase: 0), view: id(1)).0,
                       try harness.render(rain(-2, drift: drift, phase: 1), view: id(1)).0)
        XCTAssertEqual(try harness.render(rain(-2), view: id(1)).0, vertical)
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
