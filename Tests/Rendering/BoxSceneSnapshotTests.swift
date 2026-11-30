import AegisCore
import AegisMetal
import Foundation
import Metal
import XCTest

final class BoxSceneSnapshotTests: XCTestCase {
    func testSnapshotRejectsInvalidInputsAndBoundsInlineInstances() throws {
        let eye: SIMD3<Float> = [0, 3, 8]
        let target: SIMD3<Float> = [0, 1.5, -8]
        let box = try XCTUnwrap(BoxSceneSnapshot.Box(center: [0, 2, 0], size: [2, 2, 2], linearColor: [1, 0, 0]))
        XCTAssertNil(BoxSceneSnapshot.Box(center: [.infinity, 0, 0], size: [1, 1, 1], linearColor: [1, 0, 0]))
        XCTAssertNil(BoxSceneSnapshot.Box(center: .zero, size: [0, 1, 1], linearColor: [1, 0, 0]))
        XCTAssertNil(BoxSceneSnapshot.Box(center: .zero, size: [1, 1, 1], linearColor: [2, 0, 0]))
        XCTAssertNil(BoxSceneSnapshot.Box(center: .zero, size: [1, 1, 1], linearColor: [1, 0, 0], headingRadians: .nan))
        XCTAssertNil(BoxSceneSnapshot(eye: eye, target: eye, boxes: []))
        XCTAssertNil(BoxSceneSnapshot(eye: eye, target: [0, 0, 8], boxes: []))
        XCTAssertNil(BoxSceneSnapshot(eye: eye, target: [.nan, 0, 0], boxes: []))
        XCTAssertNotNil(BoxSceneSnapshot(eye: eye, target: target,
                                         boxes: Array(repeating: box, count: BoxSceneSnapshot.maximumBoxes)))
        XCTAssertNil(BoxSceneSnapshot(eye: eye, target: target,
                                      boxes: Array(repeating: box, count: BoxSceneSnapshot.maximumBoxes + 1)))
    }

    func testExplicitCameraAndBoxesRenderWithoutGameplaySnapshot() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let layout = StreetLayout(footprint: Bounds([-30, -40], [30, 25]), buildings: [],
                                  playerStart: [0, 7], carStart: [0, 0], goal: [0, -20])
        let renderer = try StreetRenderer(device: device, color: ToneMapPass.outputFormat, layout: layout)
        let allocation = try XCTUnwrap(OffscreenFramePlan(width: 256, height: 256,
                                                         maximumBufferBytes: device.maxBufferLength,
                                                         budgetBytes: 2 * 1024 * 1024))
        let targets = try StreetOffscreenBindings.allocate(plan: allocation, device: device)
        let pass = targets.makeScenePass()
        func render(eye: SIMD3<Float> = [0, 3, 8], boxes: [BoxSceneSnapshot.Box]) throws -> Data {
            let snapshot = try XCTUnwrap(BoxSceneSnapshot(eye: eye, target: [0, 1.5, -8], boxes: boxes))
            let command = try XCTUnwrap(renderer.queue.makeCommandBuffer())
            XCTAssertTrue(renderer.encode(snapshot: snapshot, aspect: 1, pass: pass, command: command))
            try targets.encodeReadback(command)
            command.commit()
            command.waitUntilCompleted()
            XCTAssertEqual(command.status, .completed)
            return Data(bytes: targets.readback.contents(), count: targets.readback.length)
        }

        let box = try XCTUnwrap(BoxSceneSnapshot.Box(center: [0, 2, 0], size: [2, 2, 2], linearColor: [1, 0, 0]))
        let noActors = try render(boxes: [])
        let filled = try render(boxes: [box])
        XCTAssertEqual(filled, try render(boxes: [box]))
        XCTAssertGreaterThan(zip(noActors, filled).filter { $0 != $1 }.count, 500)
        XCTAssertNotEqual(filled, try render(eye: [4, 3, 8], boxes: [box]))
        XCTAssertNil(renderer.cameraDiagnostic)
    }
}
