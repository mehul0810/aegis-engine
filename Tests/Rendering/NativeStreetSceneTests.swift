import AegisCore
import AegisMetal
@testable import AegisPlatform
import Metal
import XCTest

final class NativeStreetSceneTests: XCTestCase {
    private static func config() throws -> (SceneMeshResourceTable, BoxSceneSnapshot) {
        let vertices = [SceneMesh.Vertex(position: [-1, 1, 0], normal: [0, 0, 1]),
                        SceneMesh.Vertex(position: [1, 1, 0], normal: [0, 0, 1]),
                        SceneMesh.Vertex(position: [0, 3, 0], normal: [0, 0, 1])]
        let red = try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0, 1, 2], linearColor: [1, 0, 0]))
        let blue = try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0, 1, 2], linearColor: [0, 0, 1]))
        let left = SceneMeshResourceTable.Handle(rawValue: 1)
        let right = SceneMeshResourceTable.Handle(rawValue: 2)
        let table = try XCTUnwrap(SceneMeshResourceTable([.init(handle: left, mesh: red), .init(handle: right, mesh: blue)]))
        let placements = [try XCTUnwrap(BoxSceneSnapshot.MeshPlacement(translation: [-2, 0, 0], resource: left)),
                          try XCTUnwrap(BoxSceneSnapshot.MeshPlacement(translation: [2, 0, 0], resource: right))]
        let snapshot = try XCTUnwrap(BoxSceneSnapshot(eye: [0, 3, 8], target: [0, 1.5, -8],
                                                       boxes: [], meshPlacements: placements))
        return (table, snapshot)
    }

    func testExplicitConfigurationRejectsMissingAndLegacyMeshHandles() throws {
        let (table, snapshot) = try Self.config()
        XCTAssertNotNil(NativeStreetScene(meshTable: table, snapshot: snapshot))
        XCTAssertNil(NativeStreetScene(meshTable: try XCTUnwrap(SceneMeshResourceTable([])), snapshot: snapshot))
        let implicit = try XCTUnwrap(BoxSceneSnapshot.MeshPlacement(translation: .zero))
        let invalid = try XCTUnwrap(BoxSceneSnapshot(eye: snapshot.eye, target: snapshot.target,
                                                      boxes: [], meshPlacements: [implicit]))
        XCTAssertNil(NativeStreetScene(meshTable: table, snapshot: invalid))
    }

    func testNativeExplicitSceneRoutesRegisteredMeshesThroughPassPlan() async throws {
        try await MainActor.run {
            guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
            let (table, snapshot) = try Self.config()
            let config = try XCTUnwrap(NativeStreetScene(meshTable: table, snapshot: snapshot))
            let layout = StreetLayout(footprint: Bounds([-30, -40], [30, 25]), buildings: [],
                                      playerStart: [0, 7], carStart: [0, 0], goal: [0, -20])
            let host = Application(layout: layout, title: "Explicit scene fixture", presentation: nil, decoration: nil,
                                   pointLight: nil, explicitScene: config)
            let renderer = try host.startSession(device: device)
            defer { host.stopSession() }
            let plan = try XCTUnwrap(OffscreenFramePlan(width: 256, height: 256, maximumBufferBytes: device.maxBufferLength,
                                                        budgetBytes: 2 * 1024 * 1024))
            let targets = try StreetOffscreenBindings.allocate(plan: plan, device: device)
            let frame = try XCTUnwrap(NativeStreetFrameAttachments(pass: targets.makeScenePass(), drawableTexture: targets.output,
                                                                  device: device))
            let command = try XCTUnwrap(renderer.queue.makeCommandBuffer())
            let encoder = try NativeStreetPassEncoder(path: .directSDR, device: device)
            XCTAssertTrue(encoder.encode(renderer: renderer, input: .explicit(snapshot), frame: frame,
                                         slot: 0, command: command, elapsed: nil))
            try targets.encodeReadback(command)
            command.commit()
            command.waitUntilCompleted()
            XCTAssertEqual(command.status, .completed)
            let pixels = targets.readback.contents().assumingMemoryBound(to: UInt8.self)
            var redCount = 0, blueCount = 0
            for y in 76..<160 {
                for x in 20..<236 {
                    let i = (y * 256 + x) * 4
                    if x < 128, Int(pixels[i + 2]) > Int(pixels[i]) + 80 { redCount += 1 }
                    if x >= 128, Int(pixels[i]) > Int(pixels[i + 2]) + 80 { blueCount += 1 }
                }
            }
            XCTAssertGreaterThan(redCount, 100)
            XCTAssertGreaterThan(blueCount, 100)
        }
    }
}
