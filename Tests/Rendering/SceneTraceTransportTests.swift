import AegisCore
import AegisMetal
import Metal
import XCTest

final class SceneTraceTransportTests: XCTestCase {
    private let id = SceneRenderIdentifier(rawValue: 1)!
    private let origin = WorldPosition(meters: .zero)!

    // A mirror fills the view. Only reflected rays can see the red edge
    // behind the camera. Translating two pixels changes that edge's visibility.
    private func fixture(returnPath: Bool = false, glossy: Bool = false) throws -> SceneTraceRenderer {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let surface = try XCTUnwrap(SceneMesh(vertices: [
            .init(position: [-10,-10,-2], normal: [0,0,1]),
            .init(position: [10,-10,-2], normal: [0,0,1]),
            .init(position: [0,10,-2], normal: [0,0,1]),
            .init(position: [0.43,-10,1], normal: [0,0,-1]),
            .init(position: [-10,0,1], normal: [0,0,-1]),
            .init(position: [0.43,10,1], normal: [0,0,-1])
        ], indices: [0,1,2,3,4,5], materials: [
            .init(handle: .init(rawValue: 0), linearColor: [1,1,1],
                  metallicRoughness: .init(metallic: returnPath || glossy ? 0 : 1, roughness: glossy ? 0.25 : 0.08),
                  emissiveFactor: returnPath ? [0,1,0] : .zero)!,
            .init(handle: .init(rawValue: 1), linearColor: [1,1,1], emissiveFactor: returnPath ? .zero : [1,0,0])!
        ], submeshes: [
            .init(indexRange: 0..<3, material: .init(rawValue: 0))!,
            .init(indexRange: 3..<6, material: .init(rawValue: 1))!
        ]))
        return try SceneTraceRenderer(device: device, meshes: [.init(identifier: id, mesh: surface)],
                                      width: 24, height: 24)
    }

    private func scene(_ frame: UInt64, x: Double = 0, sheet: SceneGlazing? = nil) throws -> RenderSceneSnapshot {
        let camera = SceneCameraPose(position: origin.offset(by: [x,0,0])!, orientation: .identity)
        let projection = ScenePerspectiveProjection(verticalFieldOfViewRadians: 1, aspectRatio: 1,
                                                    nearPlaneMeters: 0.1, farPlaneMeters: 10)!
        let view = SceneRenderView(identifier: id, previousCameraPose: camera, currentCameraPose: camera,
            projection: projection, worldOrigin: origin, maximumAxisOffsetMeters: 32)!
        let pose = SceneRenderPose(position: origin, orientation: .identity)!
        let item = SceneRenderInstance(identifier: id, entityIdentifier: id, meshIdentifier: id,
                                       previousPose: pose, currentPose: pose)
        let budget = SceneRenderSnapshotBudget(maximumViews: 1, maximumInstances: 1, maximumLogicalBytes: 65536)!
        return try XCTUnwrap(RenderSceneSnapshot(frameIdentifier: frame, interpolationAlpha: 1,
            views: [view], instances: [item], budget: budget, localLights: nil, rain: nil, glazing: sheet))
    }

    func testGlossyFilterAgainstIndependentSeedsAtFourCameraPositions() throws {
        let renderer = try fixture(glossy: true)
        var rawError = 0.0, filteredError = 0.0
        for x in [-0.18, -0.06, 0.06, 0.18] {
            let input = try scene(1, x: x)
            // Frame 1 repeated so no temporal history can hide noise.
            func draw(_ seed: UInt32, filtered: Bool) throws -> [Double] {
                try renderer.render(input, viewID: id, cameraCutEpoch: 0, seed: seed, diffuse: false,
                    spatialFilter: true, stableReflections: true, denoiseReflections: filtered)
                    .pixels.map { Double($0.x) }
            }
            var reference = [Double](repeating: 0, count: 24*24)
            for seed: UInt32 in 100..<132 {
                let sample = try draw(seed, filtered: false)
                for i in reference.indices { reference[i] += sample[i]/32 }
            }
            for seed: UInt32 in 0..<8 {
                let raw = try draw(seed, filtered: false)
                let filtered = try draw(seed, filtered: true)
                for i in reference.indices {
                    let a = raw[i] - reference[i], b = filtered[i] - reference[i]
                    rawError += a*a
                    filteredError += b*b
                }
            }
        }
        print("Glossy squared error: \(rawError) -> \(filteredError)")
        XCTAssertGreaterThan(rawError, 0)
        XCTAssertLessThan(filteredError, rawError * 0.8)
    }

    func testSecondBounceReturnsLightOnlyViaTheOppositeWall() throws {
        // The emitting green receiver cannot see its own emission in one
        // bounce. An unlit wall behind the viewer can send it back in two.
        let renderer = try fixture(returnPath: true)
        let single = try renderer.render(scene(1), viewID: id, cameraCutEpoch: 0, seed: 0, reflections: false)
        let twice = try renderer.render(scene(2), viewID: id, cameraCutEpoch: 0, seed: 0,
                                        reflections: false, secondBounce: true)
        XCTAssertTrue(single.pixels.allSatisfy { $0 == [0,1,0,1] })
        XCTAssertTrue(twice.pixels.allSatisfy { $0.x == 0 && $0.z == 0 && $0.w == 1 })
        XCTAssertGreaterThan(twice.pixels.filter { $0.y > 1.5 }.count, 50)
        let blocked = SceneGlazing(minimum: origin.offset(by: [-16,-16,0.5])!,
            maximum: origin.offset(by: [16,16,0.5])!, absorption: 1, upper: .zero, lower: .zero)!
        let dark = try renderer.render(scene(3, sheet: blocked), viewID: id, cameraCutEpoch: 0,
                                       seed: 0, reflections: false, secondBounce: true, glazing: true)
        XCTAssertEqual(dark.pixels, single.pixels)
    }

    func testReflectedEdgeRejectsHistoryWhileMirrorStaysVisible() throws {
        let renderer = try fixture()
        let center = 12*24+12
        func draw(_ frame: UInt64, x: Double, epoch: UInt64 = 0) throws -> SceneTraceRenderer.Result {
            try renderer.render(scene(frame, x: x), viewID: id, cameraCutEpoch: epoch, seed: 0,
                                stableReflections: true)
        }
        let start = try draw(1, x: 0)
        let moved = try draw(2, x: 0.182)
        let reference = try draw(3, x: 0.182, epoch: 1)
        XCTAssertEqual(start.pixels[center+2].x, 0)
        XCTAssertGreaterThan(reference.pixels[center].x, 0.7)
        XCTAssertEqual(moved.pixels[center], reference.pixels[center])
        XCTAssertEqual(moved.pixels[center-6].w, 2)
        XCTAssertEqual(moved.history, .framesCompatible)
    }

    func testPrimaryGlassReflectsOffCameraSourceInsteadOfEnvironment() throws {
        let renderer = try fixture()
        // Full absorption isolates the front reflection from the mirror behind.
        let pane = SceneGlazing(minimum: origin.offset(by: [-1,-1,-1])!,
            maximum: origin.offset(by: [1,1,-1])!, absorption: 1, upper: [0,1,0], lower: [0,1,0])!
        let image = try renderer.render(scene(1, sheet: pane), viewID: id, cameraCutEpoch: 0,
                                        seed: 0, stableReflections: true, glazing: true)
        let center = 12*24+12
        XCTAssertEqual(Float(image.pixels[center].x), 2*0.04/1.04, accuracy: 0.001)
        XCTAssertEqual(image.pixels[center].y, 0)
        XCTAssertEqual(image.pixels[center+6].x, 0)
        XCTAssertGreaterThan(image.pixels[center+6].y, 0.07)
        let disabled = try renderer.render(scene(2, sheet: pane), viewID: id, cameraCutEpoch: 0,
                                           seed: 0, reflections: false, glazing: true)
        XCTAssertEqual(disabled.pixels[center], [0,0,0,1])
    }

    func testSheetAttenuatesReflectedEmitterButLeavesOpeningClear() throws {
        let renderer = try fixture()
        let sheet = SceneGlazing(minimum: origin.offset(by: [-1,-1,0.5])!,
            maximum: origin.offset(by: [1,1,0.5])!, openingFraction: 0.25,
            absorption: 0.5, upper: .zero, lower: .zero)!
        let clear = try renderer.render(scene(1), viewID: id, cameraCutEpoch: 0, seed: 0)
        let pane = try renderer.render(scene(2, sheet: sheet), viewID: id, cameraCutEpoch: 0, seed: 0, glazing: true)
        let center = 12*24+12
        XCTAssertGreaterThan(clear.pixels[center-4].x, 0.9)
        XCTAssertEqual(Float(pane.pixels[center-4].x), 0.46, accuracy: 0.02)
        XCTAssertEqual(clear.pixels[center-1], pane.pixels[center-1])
        XCTAssertEqual(pane.history, .currentFrameOnly(.streamedSceneChanged))
        XCTAssertEqual(try renderer.render(scene(3), viewID: id, cameraCutEpoch: 0, seed: 0).pixels, clear.pixels)
    }
}
