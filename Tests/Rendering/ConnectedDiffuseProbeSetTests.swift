import AegisCore
import AegisMetal
import XCTest

final class ConnectedDiffuseProbeSetTests: XCTestCase {
    func testConnectedBlendAndUnloadedGenerationReturnsExplicitFallback() throws {
        let first = SceneRenderIdentifier(rawValue: 1)!, second = SceneRenderIdentifier(rawValue: 2)!
        let unknown = SceneRenderIdentifier(rawValue: 3)!
        let origin = WorldPosition(meters: .zero)!
        let high = WorldPosition(meters: [2,2,2])!
        let position = WorldPosition(meters: [1,1,1])!
        func probe(_ color: SIMD3<Float>) throws -> StreetDiffuseEnvironmentProbe {
            try XCTUnwrap(StreetDiffuseEnvironmentProbe(width: 8, height: 4,
                linearRGB: .init(repeating: color, count: 32)))
        }
        func region(_ id: SceneRenderIdentifier, _ color: SIMD3<Float>) throws -> ConnectedDiffuseProbeSet.Region {
            let p = try probe(color)
            let volume = try XCTUnwrap(DiffuseIrradianceVolume(minimum: origin, maximum: high,
                dimensions: [2,2,2], probes: .init(repeating: p, count: 8), coefficientBudgetBytes: 1152))
            return .init(identifier: id, volume: volume)
        }
        let regions = [try region(first,[1,0,0]), try region(second,[0,0,1])]
        let connection = try XCTUnwrap(ConnectedDiffuseProbeSet.Connection(first,second))
        let fallback = try XCTUnwrap(try probe([0.2,0.2,0.2]).sceneDiffuseIrradiance)
        let camera = SceneCameraPose(position: position, orientation: .identity)
        let glossy = try XCTUnwrap(SceneSpecularResponse(normal: [0, 0, 1], tangent: [1, 0, 0],
            baseColor: [1, 1, 1], roughness: 0.35, center: .zero, halfExtent: [1, 1],
            radiance: .init(repeating: [1, 1, 1], count: 25)))
        let view = try XCTUnwrap(SceneRenderView(identifier: first, previousCameraPose: camera,
            currentCameraPose: camera, projection: ScenePerspectiveProjection(verticalFieldOfViewRadians: .pi/3,
                aspectRatio: 1, nearPlaneMeters: 0.1, farPlaneMeters: 100)!,
            worldOrigin: origin, maximumAxisOffsetMeters: 100,
            diffuseIrradianceProbe: try probe([4,4,4]).sceneDiffuseIrradiance)).withSpecularResponse(glossy)
        let direct = try XCTUnwrap(view.withDiffuseIrradianceProbe(from: regions[0].volume, at: position))
        XCTAssertEqual(direct.specularResponse, glossy)
        let set = try XCTUnwrap(ConnectedDiffuseProbeSet(generation: 1, regions: regions, connections: [connection],
            coefficientBudgetBytes: 2448, fallback: fallback))
        XCTAssertEqual(set.logicalCoefficientBytes, 2448)
        XCTAssertNil(ConnectedDiffuseProbeSet(generation: 1, regions: regions, connections: [connection],
            coefficientBudgetBytes: 2447, fallback: fallback))
        let transition: ConnectedDiffuseProbeSet.Selection = .transition(from: first, to: second, weight: 0.25)
        let result = try XCTUnwrap(set.resolve(view: view, receiver: position, generation: 1, selection: transition))
        XCTAssertEqual(result.source, .blended)
        XCTAssertEqual(result.view.specularResponse, glossy)
        let rgb = try XCTUnwrap(result.view.diffuseIrradianceProbe?.diffuseRadiance(normal: [0,1,0]))
        XCTAssertEqual(rgb.x, 0.75, accuracy: 1e-5)
        XCTAssertEqual(rgb.z, 0.25, accuracy: 1e-5)
        XCTAssertEqual(result.view.currentCameraPose, view.currentCameraPose)
        let evicted = try XCTUnwrap(ConnectedDiffuseProbeSet(generation: 2, regions: [regions[0]],
            connections: [connection], coefficientBudgetBytes: 1296, fallback: fallback))
        let retained = try XCTUnwrap(evicted.resolve(view: result.view, receiver: position,
            generation: 2, selection: transition))
        XCTAssertEqual(retained.source, .region(first))
        let stale = try XCTUnwrap(evicted.resolve(view: result.view, receiver: position,
            generation: 1, selection: transition))
        XCTAssertEqual(stale.source, .fallback)
        XCTAssertEqual(stale.view.diffuseIrradianceProbe, fallback)
        let denied = try XCTUnwrap(set.resolve(view: result.view, receiver: position, generation: 1,
            selection: .transition(from: first, to: unknown, weight: 0.5)))
        XCTAssertEqual(denied.source, .fallback)
        let missing = try XCTUnwrap(evicted.resolve(view: result.view, receiver: position,
            generation: 2, selection: .region(second)))
        XCTAssertEqual(missing.view.diffuseIrradianceProbe, fallback)
    }
}
