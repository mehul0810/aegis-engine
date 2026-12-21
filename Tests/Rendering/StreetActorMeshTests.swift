import AegisCore
import AegisMetal
@testable import AegisPlatform
import Metal
import XCTest

final class StreetActorMeshTests: XCTestCase {
    private static func marker(_ color: SIMD3<Float>, rotated: Bool = false) throws -> SceneMesh {
        let points: [SIMD3<Float>] = [[0.6, 0.4, 0], [1.6, 0.4, 0], [1, 2.2, 0]]
        let vertices = points.map { p in
            SceneMesh.Vertex(position: rotated ? [0, p.y, -p.x] : p,
                             normal: rotated ? [1, 0, 0] : [0, 0, 1])
        }
        return try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0, 1, 2], linearColor: color))
    }

    private static func table(rotated: Bool = false, blue: Bool = false) throws -> SceneMeshResourceTable {
        let car = try marker([1, 0, 0], rotated: rotated)
        let person = try marker(blue ? [0, 0, 1] : [0, 1, 0])
        let table = try XCTUnwrap(SceneMeshResourceTable([
            .init(handle: .init(rawValue: 12), mesh: car), .init(handle: .init(rawValue: 7), mesh: person)
        ]))
        return try XCTUnwrap(table.bindingStreetActors(vehicle: .init(rawValue: 12), pedestrian: .init(rawValue: 7)))
    }

    func testRejectsUnknownHandlesAndIncompatibleModesBeforeUpload() async throws {
        let table = try Self.table()
        XCTAssertNil(table.bindingStreetActors(vehicle: .init(rawValue: 13), pedestrian: .init(rawValue: 7)))
        XCTAssertNil(table.bindingStreetActors(vehicle: .init(rawValue: 12), pedestrian: .init(rawValue: 9)))
        let distant = StreetLayout(footprint: Bounds([-20, 2980], [20, 3020]), buildings: [],
                                   playerStart: [1, 3007], carStart: [1, 3002], goal: [1, 2990])
        XCTAssertThrowsError(try StreetRenderer(device: nil, color: .bgra8Unorm_srgb,
                                                 layout: distant, meshTable: table)) {
            guard case RenderError.badCommand = $0 else { return XCTFail("Unexpected error \($0)") }
        }
        XCTAssertThrowsError(try StreetRenderer(device: nil, color: .bgra8Unorm_srgb,
                                                 enableMotionDiagnostics: true, meshTable: table)) {
            guard case RenderError.badCommand = $0 else { return XCTFail("Unexpected error \($0)") }
        }
        try await MainActor.run {
            let presentation = NativeStreetPresentation(actorMeshes: try XCTUnwrap(SceneMeshResourceTable([])),
                                                        update: { _ in "" }, reset: {})
            let app = Application(layout: .testStreet, title: "", presentation: presentation,
                                  decoration: nil, pointLight: nil)
            XCTAssertThrowsError(try app.makeRenderer(device: nil)) {
                guard case RenderError.badCommand = $0 else { return XCTFail("Unexpected error \($0)") }
            }
        }
    }

    func testNativeAndDirectDrawingFollowSimulationAndKeepDecoration() async throws {
        try await MainActor.run {
            guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
            let table = try Self.table()
            let prop = try Self.marker([1, 1, 0])
            let presentation = NativeStreetPresentation(actorMeshes: table, update: { _ in "" }, reset: {})
            let host = try Application(layout: .testStreet, title: "", presentation: presentation,
                                       decoration: prop, pointLight: nil).makeRenderer(device: device)
            func direct(_ meshes: SceneMeshResourceTable?, decoration: SceneMesh? = nil) throws -> StreetRenderer {
                try StreetRenderer(device: device, color: .bgra8Unorm_srgb, decoration: decoration, meshTable: meshes)
            }
            var scene = StreetSimulation(layout: .testStreet).snapshot
            func pixels(_ renderer: StreetRenderer) throws -> Data {
                try readStreetPixels(renderer, device: device, scene: scene)
            }
            let reference = try direct(table, decoration: prop)
            let blue = try direct(Self.table(blue: true), decoration: prop)
            let start = try pixels(host)
            XCTAssertEqual(start, try pixels(reference))
            XCTAssertNotEqual(start, try pixels(blue))
            XCTAssertNotEqual(start, try pixels(direct(nil, decoration: prop)))
            XCTAssertNotEqual(start, try pixels(direct(table)))
            // The same triangle authored facing +X normal, pointing down -Z,
            // must land at the original +X offset after a right turn.
            let turned = try direct(Self.table(rotated: true), decoration: prop)
            XCTAssertNotEqual(start, try pixels(turned))
            scene.car.heading = .pi / 2
            XCTAssertEqual(start, try pixels(turned))
            scene.car.position.x += 2
            XCTAssertNotEqual(start, try pixels(turned))
            scene.driving = true
            XCTAssertEqual(try pixels(host), try pixels(blue))
            scene = StreetSimulation(layout: .testStreet).snapshot
            host.resetCamera()
            XCTAssertEqual(start, try pixels(host))
        }
    }
}
