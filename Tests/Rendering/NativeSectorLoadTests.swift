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
    private(set) var attempts: [[UInt64]] = []

    init(_ input: LaneInput) { self.input = input }
    func supply(_ input: LaneInput) { self.input = input }

    func load(_ request: LaneStream.Request) throws -> LanePayload {
        guard input.request == request else { throw LaneStream.Failure.payloadDoesNotMatchRequest }
        let mesh = try StaticMeshPack.read(from: input.file)
        guard SceneMeshResourceTable.logicalBytes(for: mesh) <= request.residentBytes else {
            throw StaticMeshPackError.tooLarge
        }
        let entry = SceneMeshResourceTable.Entry(handle: input.handle, mesh: mesh)
        attempts.append([input.manifest.generationID, input.collision.revision.generationID,
                         input.walkability.revision.generationID])
        return try LanePayload(manifest: input.manifest, render: .init(manifest: input.manifest, payload: entry),
                               collision: input.collision, walkability: input.walkability)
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
        // Only project the validated render entry to its native handle. Keep the
        // component identities supplied by the loader, including the original origin.
        let entry = loaded.render.payload
        let generation = try LaneActivation.Generation(
            manifest: loaded.manifest, render: .init(manifest: loaded.manifest, payload: entry.handle),
            collision: loaded.collision, walkability: loaded.walkability)
        let identity = LaneActivation.Stream.Request(id: request.id, origin: request.origin,
                                                     residentBytes: request.residentBytes, generationID: request.generationID)
        let sector = try XCTUnwrap(LaneActivation.Snapshot(generation, for: identity, relativeTo: request.origin,
                                                            maximumAxisOffsetMeters: 8))
        let placement = try XCTUnwrap(BoxSceneSnapshot.MeshPlacement(translation: sector.localOrigin, resource: entry.handle))
        let view = try XCTUnwrap(BoxSceneSnapshot(eye: [0, 3, 5], target: [1, 0.5, 0], boxes: [], meshPlacements: [placement]))
        staged = (entry, sector, view)
    }

    func proposal() -> NativeStreetScene.SectorUpdate? {
        guard let staged else { return nil }
        return .init(view: staged.view, sector: staged.sector) { [self] accepted in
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
        func input(_ version: UInt16, lane: ClosedRange<Double>) throws -> LaneInput {
            let manifest = try WorldSectorManifest(sectorID: 7, generationID: UInt64(version), origin: origin,
                                                   localBounds: bounds, residentBytes: cost)
            let cells = (0..<8).map { lane.contains(Double($0) + 0.5) }
            let tile = try XCTUnwrap(WalkabilityTile(version: 1, width: 8, height: 1, walkable: cells))
            return LaneInput(manifest: manifest, file: fixtures.appendingPathComponent("sector-\(version - 1).mesh.json"),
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
        let first = try XCTUnwrap(admission.staged)
        let table = try XCTUnwrap(SceneMeshResourceTable([first.entry]))
        let options = NativeStreetScene.MeshStreaming(budgetBytes: 2 * cost) { installed, _ in
            guard let entry = admission.staged?.entry, !installed.contains(entry.handle) else { return nil }
            return .add(entry)
        }
        let scene = try XCTUnwrap(NativeStreetScene(meshTable: table, snapshot: first.view, sectorStreaming: options) { _ in
            admission.proposal()
        })
        let session = NativeStreetSceneSession(scene: scene)
        let renderer = try StreetRenderer(device: device, color: ToneMapPass.outputFormat, layout: .testStreet,
                                          meshTable: table.enablingOffscreenReplacement())
        let meshes = try NativeStreetMeshStream(renderer: renderer, layout: .testStreet, table: table, streaming: options)
        let idle = NativeStreetSceneInput(elapsedSeconds: 0)
        XCTAssertEqual(meshes.advance(session, input: idle), .updated)
        XCTAssertTrue(admission.visible === first.sector)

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
            XCTAssertNil(admission.staged)
            XCTAssertEqual(meshes.advance(session, input: idle), .unchanged)
            XCTAssertEqual(meshes.lastChange, .unchanged)
            XCTAssertEqual(admission.commits, [1])
            XCTAssertEqual(meshes.installedHandles, [old.handle])
            XCTAssertEqual(session.snapshot, first.view)
            XCTAssertTrue(session.activeSector?.owner === first.sector)
            XCTAssertTrue(admission.visible === first.sector)
            XCTAssertTrue(first.sector.generation.collision.payload.contains(6.5))
            XCTAssertEqual(first.sector.generation.walkability.payload.route(from: [5, 0], to: [6, 0], maximumExpansions: 8),
                           .path([[5, 0], [6, 0]]))
        }
        await loader.supply(next)
        try await loads.update(overlap, retryFailedLoads: true)
        await loads.waitForLoads()
        let attempts = await loader.attempts
        XCTAssertEqual(attempts, [[1, 1, 1], [2, 1, 2], [2, 2, 1], [2, 2, 2]])
        let usage = await loads.usage
        XCTAssertEqual(usage.residentBytes, 2 * cost)
        XCTAssertEqual(usage.loadingBytes, 0)
        let ambiguous = await loads.payload(for: next.manifest.sectorID)
        XCTAssertNil(ambiguous, "A sector ID alone must not select between two resident generations")
        try await admission.stage(next.request, from: loads)
        let recovered = try XCTUnwrap(admission.staged)
        XCTAssertNotEqual(first.entry.mesh, recovered.entry.mesh)
        XCTAssertTrue(session.activeSector?.owner === first.sector)
        XCTAssertEqual(admission.commits, [1])
        XCTAssertEqual(meshes.installedHandles, [old.handle])
        XCTAssertEqual(meshes.advance(session, input: idle), .updated)
        XCTAssertEqual(meshes.lastChange, .added)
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
        let revision = ProcessInfo.processInfo.environment["GITHUB_SHA"] ?? "local"
        print("Native lane load revision=\(revision) device=\(device.name) components=\(attempts) "
              + "commits=\(admission.commits) overlapBytes=\(usage.residentBytes) finalStreamBytes=\(final.residentBytes)")
    }
}
