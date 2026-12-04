import AegisCore
import AegisMetal
@testable import AegisPlatform
import Foundation
import Metal
import XCTest

@MainActor
private final class ManualMeshPreviewSource {
    enum Failure: Error { case invalidStagedInput }

    var candidate: Result<SceneMeshResourceTable, Failure>?
    private(set) var loadCount = 0

    func load() throws -> SceneMeshResourceTable {
        loadCount += 1
        guard let candidate else { throw Failure.invalidStagedInput }
        return try candidate.get()
    }
}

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

    func testManualPreviewWaitsForDrawRetirementAndUpdatesSharedPlacementsOnly() async throws {
        try await MainActor.run {
            guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
            let left = SceneMeshResourceTable.Handle(rawValue: 5)
            let neighbor = SceneMeshResourceTable.Handle(rawValue: 9)
            let vertices = [
                SceneMesh.Vertex(position: [-0.8, 1, 0], normal: [0, 0, 1]),
                SceneMesh.Vertex(position: [0.8, 1, 0], normal: [0, 0, 1]),
                SceneMesh.Vertex(position: [0, 3, 0], normal: [0, 0, 1]),
            ]
            let oldMesh = try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0, 1, 2], linearColor: [1, 0, 0]))
            let newMesh = try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0, 1, 2], linearColor: [0, 0, 1]))
            let neighborMesh = try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0, 1, 2], linearColor: [0, 1, 0]))
            let initial = try XCTUnwrap(SceneMeshResourceTable([
                .init(handle: left, mesh: oldMesh), .init(handle: neighbor, mesh: neighborMesh)
            ]))
            let candidate = try XCTUnwrap(SceneMeshResourceTable([
                .init(handle: left, mesh: newMesh), .init(handle: neighbor, mesh: neighborMesh)
            ]))
            let leftFirst = try XCTUnwrap(BoxSceneSnapshot.MeshPlacement(translation: [-2, 0, 0], resource: left))
            let leftSecond = try XCTUnwrap(BoxSceneSnapshot.MeshPlacement(translation: [2, 0, 0], resource: left))
            let neighborPlacement = try XCTUnwrap(BoxSceneSnapshot.MeshPlacement(translation: [0, 0, -3], resource: neighbor))
            let placements = [leftFirst, leftSecond, neighborPlacement]
            let snapshot = try XCTUnwrap(BoxSceneSnapshot(eye: [0, 3, 8], target: [0, 1.5, -8],
                                                           boxes: [], meshPlacements: placements))
            let previewSource = ManualMeshPreviewSource()
            previewSource.candidate = .success(candidate)
            let replacementCharge = SceneMeshResourceTable.logicalBytes(for: newMesh)
            let maximumBytes = initial.estimatedLogicalBytes + replacementCharge
            let preview = NativeStreetScene.ManualMeshPreview(maximumLogicalMeshBytesInUse: maximumBytes) {
                try previewSource.load()
            }
            let scene = try XCTUnwrap(NativeStreetScene(meshTable: initial, snapshot: snapshot,
                                                        manualMeshPreview: preview) { current, input in
                guard input.horizontal != 0 else { return nil }
                return BoxSceneSnapshot(eye: current.eye + [0.1 * input.horizontal, 0, 0],
                                       target: current.target + [0.1 * input.horizontal, 0, 0],
                                       boxes: current.boxes, meshPlacements: current.meshPlacements)
            })
            let session = NativeStreetSceneSession(scene: scene)
            XCTAssertEqual(session.advance(.init(elapsedSeconds: 0, horizontal: 1)), .updated)
            let gameSnapshot = session.snapshot

            let layout = StreetLayout.testStreet
            let host = Application(layout: layout, title: "Manual preview fixture", presentation: nil,
                                   decoration: nil, pointLight: nil, explicitScene: scene)
            let renderer = try host.makeRenderer(device: device)
            let stream = try NativeStreetMeshStream(renderer: renderer, layout: layout, table: initial,
                                                     streaming: nil, manualPreview: preview)
            let plan = try XCTUnwrap(OffscreenFramePlan(width: 256, height: 256, maximumBufferBytes: device.maxBufferLength,
                                                        budgetBytes: 2 * 1024 * 1024))
            let targets = try StreetOffscreenBindings.allocate(plan: plan, device: device)
            let encoder = try NativeStreetPassEncoder(path: .directSDR, device: device)

            @MainActor func view(_ selected: [BoxSceneSnapshot.MeshPlacement]) throws -> BoxSceneSnapshot {
                let current = session.snapshot
                return try XCTUnwrap(BoxSceneSnapshot(eye: current.eye, target: current.target,
                                                      boxes: [], meshPlacements: selected))
            }
            @MainActor func submit(_ selected: BoxSceneSnapshot,
                                   gate: (any MTLSharedEvent)? = nil) throws -> any MTLCommandBuffer {
                let frame = try XCTUnwrap(NativeStreetFrameAttachments(pass: targets.makeScenePass(),
                                                                        drawableTexture: targets.output, device: device))
                let command = try XCTUnwrap(renderer.queue.makeCommandBuffer())
                if let gate { command.encodeWaitForEvent(gate, value: 1) }
                XCTAssertEqual(encoder.encode(renderer: renderer, input: .explicit(selected), frame: frame,
                                              slot: 0, command: command, elapsed: nil), .scene)
                try targets.encodeReadback(command)
                try stream.trackSubmission(command)
                command.commit()
                return command
            }
            @MainActor func capture(_ selected: [BoxSceneSnapshot.MeshPlacement]) throws -> Data {
                let command = try submit(try view(selected))
                command.waitUntilCompleted()
                XCTAssertEqual(command.status, .completed)
                return Data(bytes: targets.readback.contents(), count: plan.readbackBytes)
            }

            let initialFull = try capture(placements)
            let initialFirst = try capture([leftFirst])
            let initialSecond = try capture([leftSecond])
            let initialNeighbor = try capture([neighborPlacement])
            XCTAssertEqual(stream.logicalMeshBytesInUse(), initial.estimatedLogicalBytes)
            XCTAssertLessThanOrEqual(stream.logicalMeshBytesInUse(), maximumBytes)

            let gate = try XCTUnwrap(device.makeSharedEvent())
            defer { gate.signaledValue = 1 }
            let pending = try submit(try view(placements), gate: gate)
            XCTAssertFalse(stream.canSubmit())
            XCTAssertEqual(stream.previewStagedMeshes(), .waitingForRetirement)
            XCTAssertEqual(previewSource.loadCount, 0, "Do not stage while an old draw still owns the active table")
            XCTAssertEqual(stream.logicalMeshBytesInUse(), initial.estimatedLogicalBytes)
            gate.signaledValue = 1
            pending.waitUntilCompleted()
            XCTAssertEqual(pending.status, .completed)

            previewSource.candidate = .failure(.invalidStagedInput)
            guard case .rejected = stream.previewStagedMeshes() else {
                return XCTFail("Malformed staged input should preserve the current table")
            }
            XCTAssertEqual(try capture(placements), initialFull)
            XCTAssertEqual(session.snapshot, gameSnapshot)

            previewSource.candidate = .success(candidate)
            guard case let .adopted(handle, logicalBytes, maximumLogicalBytes, stageAndUploadMilliseconds)
                    = stream.previewStagedMeshes() else {
                return XCTFail("A valid one-mesh candidate should be adopted")
            }
            XCTAssertEqual(handle, left)
            XCTAssertEqual(logicalBytes, candidate.estimatedLogicalBytes)
            XCTAssertEqual(maximumLogicalBytes, maximumBytes)
            XCTAssertGreaterThanOrEqual(stageAndUploadMilliseconds, 0)
            XCTAssertEqual(session.snapshot, gameSnapshot, "Asset preview must not reset or advance game state")
            let changedFull = try capture(placements)
            XCTAssertNotEqual(changedFull, initialFull)
            XCTAssertNotEqual(try capture([leftFirst]), initialFirst, "First placement should use the recooked mesh")
            XCTAssertNotEqual(try capture([leftSecond]), initialSecond, "Second placement should use the same recooked mesh")
            XCTAssertEqual(try capture([neighborPlacement]), initialNeighbor, "Unrelated prop pixels must remain unchanged")
            XCTAssertEqual(stream.previewStagedMeshes(), .unchanged)
            XCTAssertLessThanOrEqual(stream.logicalMeshBytesInUse(), maximumBytes)
        }
    }

    func testManualPreviewRejectsIdentityAndOverlapBudgetChangesBeforeUpload() async throws {
        try await MainActor.run {
            guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
            let left = SceneMeshResourceTable.Handle(rawValue: 5)
            let neighbor = SceneMeshResourceTable.Handle(rawValue: 9)
            let vertices = [
                SceneMesh.Vertex(position: [-0.8, 1, 0], normal: [0, 0, 1]),
                SceneMesh.Vertex(position: [0.8, 1, 0], normal: [0, 0, 1]),
                SceneMesh.Vertex(position: [0, 3, 0], normal: [0, 0, 1]),
            ]
            let red = try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0, 1, 2], linearColor: [1, 0, 0]))
            let blue = try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0, 1, 2], linearColor: [0, 0, 1]))
            let green = try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0, 1, 2], linearColor: [0, 1, 0]))
            let yellow = try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0, 1, 2], linearColor: [1, 1, 0]))
            let initial = try XCTUnwrap(SceneMeshResourceTable([.init(handle: left, mesh: red),
                                                                .init(handle: neighbor, mesh: green)]))
            let changedLeft = try XCTUnwrap(SceneMeshResourceTable([.init(handle: left, mesh: blue),
                                                                   .init(handle: neighbor, mesh: green)]))
            let wrongIDs = try XCTUnwrap(SceneMeshResourceTable([.init(handle: .init(rawValue: 11), mesh: blue),
                                                                 .init(handle: neighbor, mesh: green)]))
            let twoChanges = try XCTUnwrap(SceneMeshResourceTable([.init(handle: left, mesh: blue),
                                                                   .init(handle: neighbor, mesh: yellow)]))
            let largeTexture = try XCTUnwrap(SceneMesh.BaseColor(width: 256, height: 256,
                                                                 rgba: Array(repeating: 255, count: 256 * 256 * 4)))
            let large = try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0, 1, 2],
                                                linearColor: [1, 1, 1], baseColor: largeTexture))
            let overBudget = try XCTUnwrap(SceneMeshResourceTable([.init(handle: left, mesh: large),
                                                                   .init(handle: neighbor, mesh: green)]))
            let first = try XCTUnwrap(BoxSceneSnapshot.MeshPlacement(translation: [-2, 0, 0], resource: left))
            let second = try XCTUnwrap(BoxSceneSnapshot.MeshPlacement(translation: [2, 0, 0], resource: left))
            let other = try XCTUnwrap(BoxSceneSnapshot.MeshPlacement(translation: [0, 0, -3], resource: neighbor))
            let placements = [first, second, other]
            let snapshot = try XCTUnwrap(BoxSceneSnapshot(eye: [0, 3, 8], target: [0, 1.5, -8],
                                                           boxes: [], meshPlacements: placements))
            let staged = ManualMeshPreviewSource()
            let maximumBytes = initial.estimatedLogicalBytes + SceneMeshResourceTable.logicalBytes(for: blue)
            let preview = NativeStreetScene.ManualMeshPreview(maximumLogicalMeshBytesInUse: maximumBytes) {
                try staged.load()
            }
            let scene = try XCTUnwrap(NativeStreetScene(meshTable: initial, snapshot: snapshot, manualMeshPreview: preview))
            let layout = StreetLayout.testStreet
            let host = Application(layout: layout, title: "Manual preview rejection fixture", presentation: nil,
                                   decoration: nil, pointLight: nil, explicitScene: scene)
            let renderer = try host.makeRenderer(device: device)
            let stream = try NativeStreetMeshStream(renderer: renderer, layout: layout, table: initial,
                                                     streaming: nil, manualPreview: preview)

            staged.candidate = .success(wrongIDs)
            guard case .rejected = stream.previewStagedMeshes() else { return XCTFail("Changed IDs must be rejected") }
            XCTAssertEqual(stream.logicalMeshBytesInUse(), initial.estimatedLogicalBytes)
            staged.candidate = .success(twoChanges)
            guard case .rejected = stream.previewStagedMeshes() else {
                return XCTFail("More than one changed mesh must be rejected before a swap")
            }
            XCTAssertEqual(stream.logicalMeshBytesInUse(), initial.estimatedLogicalBytes)
            staged.candidate = .success(overBudget)
            guard case .rejected = stream.previewStagedMeshes() else {
                return XCTFail("The staged mesh must fit beside the old table before GPU upload")
            }
            XCTAssertEqual(stream.logicalMeshBytesInUse(), initial.estimatedLogicalBytes)
            staged.candidate = .success(changedLeft)
            guard case let .adopted(handle, logicalBytes, maximumLogicalBytes, stageAndUploadMilliseconds)
                    = stream.previewStagedMeshes() else {
                return XCTFail("A valid one-mesh candidate should be adopted")
            }
            XCTAssertEqual(handle, left)
            XCTAssertEqual(logicalBytes, changedLeft.estimatedLogicalBytes)
            XCTAssertEqual(maximumLogicalBytes, maximumBytes)
            XCTAssertGreaterThanOrEqual(stageAndUploadMilliseconds, 0)
        }
    }
}
