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

    func testRigidBoxPairsUseActorLifetimeAndIgnoreArrayOrder() throws {
        typealias Box = BoxSceneSnapshot.Box
        typealias ActorID = BoxSceneSnapshot.ActorID
        let a = ActorID(rawValue: 1), b = ActorID(rawValue: 2)
        let replacement = ActorID(rawValue: 3)
        func box(_ id: ActorID?, x: Float, size: Float = 1, heading: Float = 0) throws -> Box {
            try XCTUnwrap(Box(center: [x, 2, 0], size: SIMD3(repeating: size), linearColor: [1, 0, 0],
                             headingRadians: heading, actorID: id))
        }
        func snapshot(_ boxes: [Box]) -> BoxSceneSnapshot? {
            BoxSceneSnapshot(eye: [0, 3, 8], target: [0, 1.5, -8], boxes: boxes)
        }
        let a0 = try box(a, x: -2), b0 = try box(b, x: 2), anonymous = try box(nil, x: 0)
        let a1 = try box(a, x: -1, heading: .pi / 2), b1 = try box(b, x: 1)
        let previous = try XCTUnwrap(snapshot([a0, anonymous, b0]))
        let current = try XCTUnwrap(snapshot([b1, a1, anonymous]))
        let pairs = current.rigidBoxPairs(previous: previous)
        XCTAssertEqual(pairs.map(\.actorID), [b, a])
        XCTAssertEqual(pairs.map(\.previous), [b0, a0])
        XCTAssertEqual(pairs.map(\.current), [b1, a1])
        XCTAssertEqual(current.rigidBoxPairs(previous: nil), [])
        XCTAssertNil(snapshot([a0, a1]))
        XCTAssertNotNil(snapshot([anonymous, anonymous]))
        let changedShape = try box(a, x: -1, size: 2)
        let respawned = try box(replacement, x: 1)
        let changed = try XCTUnwrap(snapshot([changedShape, respawned]))
        XCTAssertEqual(changed.rigidBoxPairs(previous: previous), [])
        let missing = try XCTUnwrap(snapshot([a0]))
        XCTAssertEqual(current.rigidBoxPairs(previous: missing).map(\.actorID), [a])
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
        let identified = try XCTUnwrap(BoxSceneSnapshot.Box(center: box.center, size: box.size,
                                                             linearColor: box.linearColor, actorID: .init(rawValue: 1)))
        XCTAssertEqual(filled, try render(boxes: [identified]))
        XCTAssertGreaterThan(zip(noActors, filled).filter { $0 != $1 }.count, 500)
        XCTAssertNotEqual(filled, try render(eye: [4, 3, 8], boxes: [box]))
        XCTAssertNil(renderer.cameraDiagnostic)
    }
    func testExplicitMeshPlacementsReuseUploadedSubmeshesAndPreserveIdentity() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let layout = StreetLayout(footprint: Bounds([-30, -40], [30, 25]), buildings: [],
                                  playerStart: [0, 7], carStart: [0, 0], goal: [0, -20])
        let positions: [SIMD3<Float>] = [[-0.8, 1, 0], [0, 1, 0], [0, 3, 0], [-0.8, 3, 0],
                                         [0, 1, 0], [0.8, 1, 0], [0.8, 3, 0], [0, 3, 0]]
        let red = try XCTUnwrap(SceneMesh.Material(handle: .init(rawValue: 2), linearColor: [1, 0, 0]))
        let blue = try XCTUnwrap(SceneMesh.Material(handle: .init(rawValue: 5), linearColor: [0, 0, 1]))
        let draws = [try XCTUnwrap(SceneMesh.Submesh(indexRange: 0..<6, material: red.handle)),
                     try XCTUnwrap(SceneMesh.Submesh(indexRange: 6..<12, material: blue.handle))]
        let mesh = try XCTUnwrap(SceneMesh(vertices: positions.map { .init(position: $0, normal: [0, 0, 1]) },
                                           indices: [0, 1, 2, 0, 2, 3, 4, 5, 6, 4, 6, 7],
                                           materials: [red, blue], submeshes: draws))
        let renderer = try StreetRenderer(device: device, color: ToneMapPass.outputFormat, layout: layout, decoration: mesh)
        let emptyRenderer = try StreetRenderer(device: device, color: ToneMapPass.outputFormat, layout: layout)
        let plan = try XCTUnwrap(OffscreenFramePlan(width: 256, height: 256, maximumBufferBytes: device.maxBufferLength,
                                                    budgetBytes: 2 * 1024 * 1024))
        let targets = try StreetOffscreenBindings.allocate(plan: plan, device: device)
        let pass = targets.makeScenePass()
        typealias Placement = BoxSceneSnapshot.MeshPlacement
        func render(_ placements: [Placement]?) throws -> Data {
            let snapshot = try XCTUnwrap(BoxSceneSnapshot(eye: [0, 3, 8], target: [0, 1.5, -8],
                                                           boxes: [], meshPlacements: placements))
            let command = try XCTUnwrap(renderer.queue.makeCommandBuffer())
            XCTAssertTrue(renderer.encode(snapshot: snapshot, aspect: 1, pass: pass, command: command))
            try targets.encodeReadback(command)
            command.commit()
            command.waitUntilCompleted()
            XCTAssertEqual(command.status, .completed)
            return Data(bytes: targets.readback.contents(), count: targets.readback.length)
        }
        let identity = try XCTUnwrap(Placement(translation: .zero))
        XCTAssertEqual(try render(nil), try render([identity]))
        let hidden = try render([])
        let left = try XCTUnwrap(Placement(translation: [-2, 0, 0], uniformScale: 0.9))
        let right = try XCTUnwrap(Placement(translation: [2, 0, 0], headingRadians: 0.2))
        let pair = try render([left, right])
        for range in [0..<128, 128..<256] {
            var redPixels = 0, bluePixels = 0
            for y in 0..<256 {
                for x in range {
                    let i = (y * 256 + x) * 4
                    let red = Int(pair[i + 2]), blue = Int(pair[i])
                    if red > Int(hidden[i + 2]) + 30, red > blue + 30 { redPixels += 1 }
                    if blue > Int(hidden[i]) + 30, blue > red + 30 { bluePixels += 1 }
                }
            }
            XCTAssertGreaterThan(redPixels, 100)
            XCTAssertGreaterThan(bluePixels, 100)
        }
        XCTAssertNil(Placement(translation: .zero, uniformScale: -1))
        XCTAssertNil(Placement(translation: [.nan, 0, 0]))
        XCTAssertNil(BoxSceneSnapshot(eye: [0, 3, 8], target: [0, 1.5, -8], boxes: [],
                                      meshPlacements: Array(repeating: identity, count: BoxSceneSnapshot.maximumMeshPlacements + 1)))
        let unsupported = try XCTUnwrap(BoxSceneSnapshot(eye: [0, 3, 8], target: [0, 1.5, -8],
                                                        boxes: [], meshPlacements: [identity]))
        let command = try XCTUnwrap(emptyRenderer.queue.makeCommandBuffer())
        XCTAssertFalse(emptyRenderer.encode(snapshot: unsupported, aspect: 1, pass: pass, command: command))
    }

}
