import AegisAssets
import AegisCore
import AegisMetal
@testable import AegisPlatform
import Foundation
import Metal
import XCTest

private typealias LanePayload = WorldSectorGeneration<SceneMeshResourceTable.Entry, ClosedRange<Double>, WalkabilityTile>
private typealias LaneStream = WorldSectorStream<UInt64, LanePayload>
private typealias LaneActivation = WorldSectorActivation<SceneMeshResourceTable.Handle, ClosedRange<Double>, WalkabilityTile>

/// The two bundled meshes are alternative versions of one synthetic lane.
private struct LaneInput: Sendable {
    let manifest: WorldSectorManifest
    let file: URL
    let handle: SceneMeshResourceTable.Handle
    var collision: WorldSectorComponent<ClosedRange<Double>>
    var walkability: WorldSectorComponent<WalkabilityTile>

    var request: LaneStream.Request {
        .init(id: manifest.sectorID, origin: manifest.origin, residentBytes: manifest.residentBytes,
              generationID: manifest.generationID)
    }
}

private actor LaneLoader {
    private var input: LaneInput
    private var pause: (XCTestExpectation, AsyncStream<Void>)?
    private(set) var attempts: [[UInt64]] = []

    init(_ input: LaneInput) { self.input = input }
    func supply(_ input: LaneInput, pause: (XCTestExpectation, AsyncStream<Void>)? = nil) {
        self.input = input
        self.pause = pause
    }

    func load(_ request: LaneStream.Request) async throws -> LanePayload {
        guard input.request == request else { throw LaneStream.Failure.payloadDoesNotMatchRequest }
        let mesh = try StaticMeshPack.read(from: input.file)
        guard SceneMeshResourceTable.logicalBytes(for: mesh) <= request.residentBytes else {
            throw StaticMeshPackError.tooLarge
        }
        let entry = SceneMeshResourceTable.Entry(handle: input.handle, mesh: mesh)
        attempts.append([input.manifest.generationID, input.collision.revision.generationID,
                         input.walkability.revision.generationID])
        let payload = try LanePayload(manifest: input.manifest, render: .init(manifest: input.manifest, payload: entry),
                                     collision: input.collision, walkability: input.walkability)
        if let (ready, release) = pause {
            pause = nil
            ready.fulfill()
            for await _ in release { break }
        }
        return payload
    }
}

@MainActor
private final class LaneAdmission {
    private(set) var staged: (entry: SceneMeshResourceTable.Entry, sector: LaneActivation.Snapshot, view: BoxSceneSnapshot)?
    private(set) var visible: LaneActivation.Snapshot?
    private(set) var commits: [UInt64] = []

    func stage(_ request: LaneStream.Request, from stream: LaneStream) async throws {
        staged = nil
        guard let loaded = await stream.payload(for: request) else { return }
        let entry = loaded.render.payload
        let identity = LaneActivation.Stream.Request(id: request.id, origin: request.origin,
                                                     residentBytes: request.residentBytes, generationID: request.generationID)
        let sector = try XCTUnwrap(NativeStreetScene.prepareLoadedSector(
            loaded, for: identity, relativeTo: request.origin, maximumAxisOffsetMeters: 8))
        let placement = try XCTUnwrap(BoxSceneSnapshot.MeshPlacement(translation: sector.localOrigin, resource: entry.handle))
        let view = try XCTUnwrap(BoxSceneSnapshot(eye: [0, 3, 5], target: [1, 0.5, 0], boxes: [], meshPlacements: [placement]))
        staged = (entry, sector, view)
    }

    func proposal() -> NativeStreetScene.SectorUpdate? {
        guard let staged else { return nil }
        return .init(view: staged.view, sector: staged.sector) { [self] accepted in
            self.staged = nil
            visible = accepted
            commits.append(accepted.generation.manifest.generationID)
        }
    }
}

final class NativeSectorLoadTests: XCTestCase {
    func testMixedLaneRevisionsKeepAcceptedSectorUntilCorrectedRetry() async throws {
        try await Self.checkLane()
    }

    @MainActor
    private static func checkLane() async throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Samples/NativeWindow/SectorFixtures")
        let origin = try XCTUnwrap(WorldPosition(meters: [1e12, 0, 1e12]))
        let bounds = try XCTUnwrap(WorldSectorLocalBounds(minimum: [0, -1, -3], maximum: [8, 3, 3]))
        let cost = 512
        func input(_ version: UInt16, fileIndex: UInt16? = nil, lane: ClosedRange<Double>) throws -> LaneInput {
            let manifest = try WorldSectorManifest(sectorID: 7, generationID: UInt64(version), origin: origin,
                                                   localBounds: bounds, residentBytes: cost)
            let cells = (0..<8).map { lane.contains(Double($0) + 0.5) }
            let tile = try XCTUnwrap(WalkabilityTile(version: 1, width: 8, height: 1, walkable: cells))
            return LaneInput(manifest: manifest, file: fixtures.appendingPathComponent("sector-\(fileIndex ?? (version - 1)).mesh.json"),
                             handle: .init(rawValue: version), collision: .init(manifest: manifest, payload: lane),
                             walkability: .init(manifest: manifest, payload: tile))
        }
        let old = try input(1, lane: 0.5...8)
        let next = try input(2, lane: 0.5...5.5)
        let loader = LaneLoader(old)
        let loads = try XCTUnwrap(LanePayload.makeValidatedStream(
            maximumSectors: 2, maximumSectorBytes: cost, maximumResidentBytes: 2 * cost, maximumConcurrentLoads: 1
        ) { request in try await loader.load(request) })
        let admission = LaneAdmission()
        try await loads.update([old.request])
        await loads.waitForLoads()
        try await admission.stage(old.request, from: loads)
        let firstOwner = WeakSectorReference(admission.staged?.sector)
        let initialEntry = try XCTUnwrap(admission.staged?.entry)
        let initialView = try XCTUnwrap(admission.staged?.view)
        let table = try XCTUnwrap(SceneMeshResourceTable([initialEntry]))
        let options = NativeStreetScene.MeshStreaming(budgetBytes: 2 * cost) { installed, _ in
            if admission.visible?.generation.manifest == next.manifest, installed.contains(old.handle) {
                return .evict(old.handle)
            }
            if admission.visible?.generation.manifest.generationID == 3, installed.contains(next.handle) {
                return .evict(next.handle)
            }
            guard let entry = admission.staged?.entry, !installed.contains(entry.handle) else { return nil }
            return .add(entry)
        }
        let scene = try XCTUnwrap(NativeStreetScene(meshTable: table, snapshot: initialView, sectorStreaming: options) { _ in
            admission.proposal()
        })
        let session = NativeStreetSceneSession(scene: scene)
        // Match SectorRoute.layout. The default street's road covers the lane at y = 0.
        let layout = StreetLayout(footprint: Bounds([-8, 120], [8, 136]), buildings: [],
                                  playerStart: [0, 125], carStart: [0, 126], goal: [0, 130])
        let renderer = try StreetRenderer(device: device, color: ToneMapPass.outputFormat, layout: layout,
                                          meshTable: table.enablingOffscreenReplacement())
        let meshes = try NativeStreetMeshStream(renderer: renderer, layout: layout, table: table, streaming: options)
        let idle = NativeStreetSceneInput(elapsedSeconds: 0)
        XCTAssertEqual(meshes.advance(session, input: idle), .updated)
        XCTAssertNotNil(firstOwner.value)
        XCTAssertTrue(admission.visible === firstOwner.value)

        let plan = try XCTUnwrap(OffscreenFramePlan(width: 128, height: 128, maximumBufferBytes: device.maxBufferLength,
                                                    budgetBytes: 1024 * 1024))
        let targets = try StreetOffscreenBindings.allocate(plan: plan, device: device)
        @MainActor func submit(gate: (any MTLSharedEvent)? = nil, omitLane: Bool = false) throws -> any MTLCommandBuffer {
            let command = try XCTUnwrap(renderer.queue.makeCommandBuffer())
            if let gate { command.encodeWaitForEvent(gate, value: 1) }
            var view = session.snapshot
            if omitLane {
                view = try XCTUnwrap(BoxSceneSnapshot(eye: view.eye, target: view.target, boxes: view.boxes, meshPlacements: []))
            }
            XCTAssertTrue(renderer.encode(snapshot: view, aspect: 1, pass: targets.makeScenePass(), command: command))
            try targets.encodeReadback(command)
            try meshes.trackSubmission(command, retaining: session.activeSector)
            command.commit()
            return command
        }
        @MainActor func pixels(_ command: any MTLCommandBuffer) -> Data {
            command.waitUntilCompleted()
            XCTAssertEqual(command.status, .completed)
            return Data(bytes: targets.readback.contents(), count: plan.readbackBytes)
        }
        // The center ray hits the interior of both tiles. Ignore alpha and row padding.
        func centerBGR(_ image: Data) -> [UInt8] {
            let offset = (plan.height / 2) * plan.readbackStride + (plan.width / 2) * 4
            return Array(image[offset..<(offset + 3)])
        }
        let hidden = try centerBGR(pixels(submit(omitLane: true)))
        let baseline = try pixels(submit())
        let original = centerBGR(baseline)
        XCTAssertNotEqual(original, hidden, "The initial lane must be visible")
        let initialBytes = meshes.logicalMeshBytesInUse()
        @MainActor func assertPreviousSector() throws {
            let accepted = try XCTUnwrap(firstOwner.value)
            XCTAssertNil(admission.staged)
            XCTAssertEqual(meshes.advance(session, input: idle), .unchanged)
            XCTAssertEqual(meshes.lastChange, .unchanged)
            XCTAssertEqual(admission.commits, [1])
            XCTAssertEqual(meshes.installedHandles, [old.handle])
            XCTAssertEqual(meshes.logicalMeshBytesInUse(), initialBytes)
            XCTAssertEqual(session.snapshot, initialView)
            XCTAssertTrue(session.activeSector?.owner === accepted)
            XCTAssertTrue(admission.visible === accepted)
            XCTAssertTrue(accepted.generation.collision.payload.contains(6.5))
            XCTAssertEqual(accepted.generation.walkability.payload.route(from: [5, 0], to: [6, 0], maximumExpansions: 8),
                           .path([[5, 0], [6, 0]]))
            XCTAssertEqual(try pixels(submit()), baseline)
        }

        // Change only one revision tag per attempt. Both use the correct replacement payloads.
        var staleLane = next
        staleLane.collision = .init(manifest: old.manifest, payload: next.collision.payload)
        var staleTile = next
        staleTile.walkability = .init(manifest: old.manifest, payload: next.walkability.payload)
        let overlap = [old.request, next.request]
        for (attempt, candidate) in [staleLane, staleTile].enumerated() {
            await loader.supply(candidate)
            try await loads.update(overlap, retryFailedLoads: attempt > 0)
            await loads.waitForLoads()
            let error = await loads.loadError(for: next.request)
            let usage = await loads.usage
            XCTAssertEqual(usage.loadingBytes, 0)
            try await admission.stage(next.request, from: loads)
            XCTAssertEqual(error as? LanePayload.Rejection, .componentRevisionMismatch)
            XCTAssertEqual(usage.residentBytes, cost)
            try assertPreviousSector()
        }
        let prepared = XCTestExpectation(description: "Corrected lane prepared before stream admission")
        let (release, permit) = AsyncStream<Void>.makeStream()
        defer { permit.finish() }
        await loader.supply(next, pause: (prepared, release))
        try await loads.update(overlap, retryFailedLoads: true)
        let result = await XCTWaiter.fulfillment(of: [prepared], timeout: 10)
        XCTAssertEqual(result, .completed)
        let pending = await loads.usage
        XCTAssertEqual(pending.loadingBytes, cost)
        XCTAssertEqual(pending.residentBytes, cost)
        try await admission.stage(next.request, from: loads)
        try assertPreviousSector()
        permit.finish()
        await loads.waitForLoads()
        let attempts = await loader.attempts
        XCTAssertEqual(attempts, [[1, 1, 1], [2, 1, 2], [2, 2, 1], [2, 2, 2]])
        let usage = await loads.usage
        XCTAssertEqual(usage.residentBytes, 2 * cost)
        XCTAssertEqual(usage.loadingBytes, 0)
        let ambiguous = await loads.payload(for: next.manifest.sectorID)
        XCTAssertNil(ambiguous, "A sector ID alone must not select between two resident generations")
        let corrected = await loads.payload(for: next.request)
        let previous = LaneActivation.Stream.Request(id: old.request.id, origin: origin, residentBytes: cost,
                                                     generationID: old.manifest.generationID)
        XCTAssertNil(try NativeStreetScene.prepareLoadedSector(
            XCTUnwrap(corrected), for: previous, relativeTo: origin, maximumAxisOffsetMeters: 8))
        try await admission.stage(next.request, from: loads)
        let recovered = try XCTUnwrap(admission.staged)
        XCTAssertNotEqual(initialEntry.mesh, recovered.entry.mesh)
        XCTAssertTrue(session.activeSector?.owner === firstOwner.value)
        XCTAssertEqual(admission.commits, [1])
        XCTAssertEqual(meshes.installedHandles, [old.handle])
        let fence = try XCTUnwrap(device.makeSharedEvent())
        defer { fence.signaledValue = 1 }
        let held = try submit(gate: fence)
        let uploadStart = DispatchTime.now().uptimeNanoseconds
        XCTAssertEqual(meshes.advance(session, input: idle), .updated)
        XCTAssertEqual(meshes.lastChange, .added)
        let uploadMS = Double(DispatchTime.now().uptimeNanoseconds - uploadStart) / 1e6
        print("Sector replacement CPU admission ms \(uploadMS)")
        if ProcessInfo.processInfo.environment["AEGIS_MEASURE_SECTOR"] == "1" {
            XCTAssertLessThan(uploadMS, 33.34)
        }
        XCTAssertEqual(meshes.installedHandles, [old.handle, next.handle])
        XCTAssertEqual(admission.commits, [1, 2])
        XCTAssertTrue(session.activeSector?.owner === recovered.sector)
        XCTAssertTrue(admission.visible === recovered.sector)
        XCTAssertEqual(session.snapshot, recovered.view)
        XCTAssertEqual(session.snapshot.meshPlacements?.first?.resource, next.handle)
        XCTAssertEqual(recovered.sector.frameOrigin, origin)
        XCTAssertEqual(recovered.sector.generation.manifest, next.manifest)
        XCTAssertFalse(recovered.sector.generation.collision.payload.contains(6.5))
        XCTAssertEqual(recovered.sector.generation.walkability.payload.route(from: [5, 0], to: [6, 0], maximumExpansions: 8),
                       .unreachable)
        try await loads.update([next.request])
        let final = await loads.usage
        let retired = await loads.payload(for: old.request)
        XCTAssertNil(retired)
        XCTAssertEqual(final.residentBytes, cost)
        XCTAssertEqual(final.loadingBytes, 0)
        // The stream released the old payload. The blocked draw still owns its mesh charge.
        XCTAssertEqual(meshes.advance(session, input: idle), .unchanged)
        XCTAssertEqual(meshes.lastChange, .evicted)
        XCTAssertEqual(meshes.installedHandles, [next.handle])
        let remainingBytes = SceneMeshResourceTable.logicalBytes(for: recovered.entry.mesh)
        let heldBytes = meshes.logicalMeshBytesInUse()
        XCTAssertEqual(heldBytes, initialBytes + remainingBytes)
        XCTAssertNotNil(firstOwner.value)
        XCTAssertNotEqual(held.status, .completed)
        fence.signaledValue = 1
        XCTAssertEqual(pixels(held), baseline)
        XCTAssertNil(firstOwner.value)
        XCTAssertEqual(meshes.logicalMeshBytesInUse(), remainingBytes)
        let replacement = try pixels(submit())
        XCTAssertNotEqual(replacement, baseline)
        let correctedColor = centerBGR(replacement)
        XCTAssertNotEqual(correctedColor, hidden, "The replacement lane must be visible")
        XCTAssertNotEqual(correctedColor, original, "The new material must change the lane itself")
        XCTAssertEqual(admission.commits, [1, 2])
        // Replay the original lane with a fresh identity and no artificial GPU wait.
        let back = try input(3, fileIndex: 0, lane: 0.5...8)
        await loader.supply(back)
        try await loads.update([next.request, back.request])
        await loads.waitForLoads()
        let backUsage = await loads.usage
        XCTAssertEqual(backUsage.residentBytes, 2 * cost)
        try await admission.stage(back.request, from: loads)
        let start = DispatchTime.now().uptimeNanoseconds
        XCTAssertEqual(meshes.advance(session, input: idle), .updated)
        let restored = try submit()
        let restoredImage = pixels(restored)
        let wallMS = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
        print("Sector return admission through readback ms \(wallMS) hitch \(wallMS > 33.34)")
        if ProcessInfo.processInfo.environment["AEGIS_MEASURE_SECTOR"] == "1" {
            XCTAssertLessThan(wallMS, 33.34)
        }
        XCTAssertTrue(restoredImage == baseline)
        XCTAssertEqual(admission.commits, [1, 2, 3])
        let current = try XCTUnwrap(admission.visible)
        XCTAssertEqual(current.generation.manifest, back.manifest)
        XCTAssertTrue(current.generation.collision.payload.contains(6.5))
        XCTAssertEqual(current.generation.walkability.payload.route(from: [5, 0], to: [6, 0], maximumExpansions: 8),
                       .path([[5, 0], [6, 0]]))
        try await loads.update([back.request])
        XCTAssertEqual(meshes.advance(session, input: idle), .unchanged)
        XCTAssertEqual(meshes.installedHandles, [back.handle])
        XCTAssertEqual(meshes.logicalMeshBytesInUse(), initialBytes)
        let allAttempts = await loader.attempts
        let revision = ProcessInfo.processInfo.environment["GITHUB_SHA"] ?? "local"
        print("Native lane load revision=\(revision) device=\(device.name) components=\(allAttempts) "
              + "commits=\(admission.commits) overlapBytes=\(usage.residentBytes) outboundStreamBytes=\(final.residentBytes) "
              + "pendingLoadBytes=\(pending.loadingBytes) heldMeshBytes=\(heldBytes) finalMeshBytes=\(meshes.logicalMeshBytesInUse()) "
              + "centerBGR(hidden,old,new)=\([hidden, original, correctedColor])")
    }
}
