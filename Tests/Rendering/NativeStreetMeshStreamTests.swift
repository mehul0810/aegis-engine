import AegisCore
import AegisMetal
@testable import AegisPlatform
import Foundation
import Metal
import XCTest

final class NativeStreetMeshStreamTests: XCTestCase {
    func testNativeMeshChangesRespectTheHeldSceneAndPendingDraw() async throws {
        try await MainActor.run {
            guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
            let first = SceneMeshResourceTable.Handle(rawValue: 1)
            let second = SceneMeshResourceTable.Handle(rawValue: 2)
            let third = SceneMeshResourceTable.Handle(rawValue: 3)
            let vertices = [
                SceneMesh.Vertex(position: [-0.8, 1, 0], normal: [0, 0, 1]),
                SceneMesh.Vertex(position: [0.8, 1, 0], normal: [0, 0, 1]),
                SceneMesh.Vertex(position: [0, 3, 0], normal: [0, 0, 1]),
            ]
            let red = try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0, 1, 2], linearColor: [1, 0, 0]))
            let blue = try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0, 1, 2], linearColor: [0, 0, 1]))
            let table = try XCTUnwrap(SceneMeshResourceTable([.init(handle: first, mesh: red)]))
            func view(for handle: SceneMeshResourceTable.Handle) throws -> BoxSceneSnapshot {
                let placement = try XCTUnwrap(BoxSceneSnapshot.MeshPlacement(translation: .zero, resource: handle))
                return try XCTUnwrap(BoxSceneSnapshot(eye: [0, 3, 8], target: [0, 1.5, -8],
                                                      boxes: [], meshPlacements: [placement]))
            }
            let firstView = try view(for: first)
            let secondView = try view(for: second)
            var change: NativeStreetScene.MeshStreaming.Change?
            let options = NativeStreetScene.MeshStreaming(budgetBytes: 2 * table.estimatedLogicalBytes) { _, _ in
                change
            }
            let scene = try XCTUnwrap(NativeStreetScene(meshTable: table, snapshot: firstView, meshStreaming: options) {
                _, input in
                if input.horizontal > 0 { return secondView }
                if input.horizontal < 0 { return firstView }
                return nil
            })
            let reducer = NativeStreetSceneSession(scene: scene)
            let layout = StreetLayout.testStreet
            let host = Application(layout: layout, title: "Native streaming fixture", presentation: nil,
                                   decoration: nil, pointLight: nil, explicitScene: scene)
            let renderer = try host.makeRenderer(device: device)
            let stream = try NativeStreetMeshStream(renderer: renderer, layout: layout, table: table, streaming: options)
            let idle = NativeStreetSceneInput(elapsedSeconds: 0)
            let forward = NativeStreetSceneInput(elapsedSeconds: 0, horizontal: 1)
            let backward = NativeStreetSceneInput(elapsedSeconds: 0, horizontal: -1)
            change = .evict(first)
            XCTAssertEqual(stream.advance(reducer, input: idle), .unchanged)
            XCTAssertEqual(stream.lastChange, .stillReferenced)
            change = nil
            XCTAssertEqual(stream.advance(reducer, input: forward), .rejectedResource)
            XCTAssertEqual(reducer.snapshot, firstView)

            let plan = try XCTUnwrap(OffscreenFramePlan(width: 128, height: 128, maximumBufferBytes: device.maxBufferLength,
                                                        budgetBytes: 1024 * 1024))
            let oldTargets = try StreetOffscreenBindings.allocate(plan: plan, device: device)
            let nextTargets = try StreetOffscreenBindings.allocate(plan: plan, device: device)
            let encoder = try NativeStreetPassEncoder(path: .directSDR, device: device)
            @MainActor func submit(_ targets: StreetOffscreenBindings, gate: (any MTLSharedEvent)? = nil) throws -> any MTLCommandBuffer {
                let frame = try XCTUnwrap(NativeStreetFrameAttachments(pass: targets.makeScenePass(),
                                                                        drawableTexture: targets.output, device: device))
                let command = try XCTUnwrap(renderer.queue.makeCommandBuffer())
                if let gate { command.encodeWaitForEvent(gate, value: 1) }
                XCTAssertEqual(encoder.encode(renderer: renderer, input: .explicit(reducer.snapshot), frame: frame,
                                              slot: 0, command: command, elapsed: nil), .scene)
                try targets.encodeReadback(command)
                try stream.trackSubmission(command)
                command.commit()
                return command
            }
            let gate = try XCTUnwrap(device.makeSharedEvent())
            defer { gate.signaledValue = 1 }
            let old = try submit(oldTargets, gate: gate)
            XCTAssertFalse(stream.canSubmit())
            change = .add(.init(handle: second, mesh: blue))
            XCTAssertEqual(stream.advance(reducer, input: forward), .updated)
            XCTAssertEqual(stream.lastChange, .added)
            change = .evict(first)
            XCTAssertEqual(stream.advance(reducer, input: backward), .rejectedResource)
            XCTAssertEqual(stream.lastChange, .evicted)
            XCTAssertEqual(reducer.snapshot, secondView)
            change = .add(.init(handle: third, mesh: red))
            XCTAssertEqual(stream.advance(reducer, input: idle), .unchanged)
            XCTAssertEqual(stream.lastChange, .rejected(.meshBudgetExceeded))
            XCTAssertTrue(stream.canSubmit())
            let new = try submit(nextTargets)
            gate.signaledValue = 1
            new.waitUntilCompleted()
            old.waitUntilCompleted()
            XCTAssertEqual(new.status, .completed)
            XCTAssertEqual(old.status, .completed)
            XCTAssertEqual(stream.advance(reducer, input: idle), .unchanged)
            XCTAssertEqual(stream.lastChange, .added)
            let oldPixels = Data(bytes: oldTargets.readback.contents(), count: plan.readbackBytes)
            let newPixels = Data(bytes: nextTargets.readback.contents(), count: plan.readbackBytes)
            XCTAssertGreaterThan(Set(oldPixels).count, 12)
            XCTAssertNotEqual(oldPixels, newPixels)
        }
    }
}
