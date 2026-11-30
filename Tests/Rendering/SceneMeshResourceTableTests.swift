import AegisCore
import AegisMetal
import Foundation
import Metal
import XCTest

final class SceneMeshResourceTableTests: XCTestCase {
    private let vertices = [SceneMesh.Vertex(position: [-0.8, 1, 0], normal: [0, 0, 1]),
                            SceneMesh.Vertex(position: [0.8, 1, 0], normal: [0, 0, 1]),
                            SceneMesh.Vertex(position: [0, 3, 0], normal: [0, 0, 1])]

    func testRegistrationRejectsDuplicatesExcessCountAndAggregateTextureBytes() throws {
        let mesh = try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0, 1, 2], linearColor: [1, 0, 0]))
        let entry = SceneMeshResourceTable.Entry(handle: .init(rawValue: 0), mesh: mesh)
        XCTAssertNotNil(SceneMeshResourceTable([entry]))
        XCTAssertNil(SceneMeshResourceTable([entry, entry]))
        XCTAssertNil(SceneMeshResourceTable((0...SceneMeshResourceTable.maximumEntries).map {
            .init(handle: .init(rawValue: UInt16($0)), mesh: mesh)
        }))
        let image = try XCTUnwrap(SceneMesh.BaseColor(width: 256, height: 256,
                                                     rgba: Array(repeating: 255, count: 256 * 256 * 4)))
        let materials = try (0..<16).map {
            try XCTUnwrap(SceneMesh.Material(handle: .init(rawValue: UInt16($0)), linearColor: [1, 1, 1],
                                            baseColor: image))
        }
        let submeshes = try materials.enumerated().map { index, material in
            try XCTUnwrap(SceneMesh.Submesh(indexRange: index * 3..<(index * 3 + 3), material: material.handle))
        }
        let large = try XCTUnwrap(SceneMesh(vertices: vertices, indices: Array(repeating: [UInt16(0), 1, 2], count: 16)
                                            .flatMap { $0 }, materials: materials, submeshes: submeshes))
        XCTAssertNil(SceneMeshResourceTable([.init(handle: .init(rawValue: 1), mesh: large)]))
    }

    func testDistinctResourceHandlesDrawOwnMaterialsOnMetal() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let red = try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0, 1, 2], linearColor: [1, 0, 0]))
        let blue = try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0, 1, 2], linearColor: [0, 0, 1]))
        let redHandle = SceneMeshResourceTable.Handle(rawValue: 20)
        let blueHandle = SceneMeshResourceTable.Handle(rawValue: 2)
        let table = try XCTUnwrap(SceneMeshResourceTable([.init(handle: redHandle, mesh: red),
                                                         .init(handle: blueHandle, mesh: blue)]))
        let layout = StreetLayout(footprint: Bounds([-30, -40], [30, 25]), buildings: [],
                                  playerStart: [0, 7], carStart: [0, 0], goal: [0, -20])
        let renderer = try StreetRenderer(device: device, color: ToneMapPass.outputFormat, layout: layout, meshTable: table)
        let plan = try XCTUnwrap(OffscreenFramePlan(width: 256, height: 256, maximumBufferBytes: device.maxBufferLength,
                                                    budgetBytes: 2 * 1024 * 1024))
        let targets = try StreetOffscreenBindings.allocate(plan: plan, device: device)
        let pass = targets.makeScenePass()
        func view(_ placement: [BoxSceneSnapshot.MeshPlacement]) throws -> BoxSceneSnapshot {
            try XCTUnwrap(BoxSceneSnapshot(eye: [0, 3, 8], target: [0, 1.5, -8], boxes: [], meshPlacements: placement))
        }
        let unknown = try XCTUnwrap(BoxSceneSnapshot.MeshPlacement(translation: .zero, resource: .init(rawValue: 8)))
        let rejected = try XCTUnwrap(renderer.queue.makeCommandBuffer())
        XCTAssertFalse(renderer.encode(snapshot: try view([unknown]), aspect: 1, pass: pass, command: rejected))

        let left = try XCTUnwrap(BoxSceneSnapshot.MeshPlacement(translation: [-2, 0, 0], resource: redHandle))
        let right = try XCTUnwrap(BoxSceneSnapshot.MeshPlacement(translation: [2, 0, 0], resource: blueHandle))
        let command = try XCTUnwrap(renderer.queue.makeCommandBuffer())
        XCTAssertTrue(renderer.encode(snapshot: try view([right, left]), aspect: 1, pass: pass, command: command))
        try targets.encodeReadback(command)
        command.commit()
        command.waitUntilCompleted()
        XCTAssertEqual(command.status, .completed)
        let pixels = targets.readback.contents().assumingMemoryBound(to: UInt8.self)
        var redLeft = 0, blueRight = 0
        for y in 76..<160 {
            for x in 20..<236 {
                let start = (y * 256 + x) * 4
                let red = Int(pixels[start + 2]), green = Int(pixels[start + 1]), blue = Int(pixels[start])
                if x < 128, red > blue + 80, red > green + 80 { redLeft += 1 }
                if x >= 128, blue > red + 80, blue > green + 80 { blueRight += 1 }
            }
        }
        XCTAssertGreaterThan(redLeft, 100)
        XCTAssertGreaterThan(blueRight, 100)
    }
}
