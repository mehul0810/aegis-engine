import AegisCore
import AegisMetal
import AegisPhysics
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

private typealias Activation = WorldSectorActivation<SceneMeshResourceTable.Handle, SectorCollisionFixture, WalkabilityTile>

@MainActor
private final class NativeMeshFixture {
    var change: NativeStreetScene.MeshStreaming.Change?
    var proposed: Activation.Snapshot?
    private(set) var published: Activation.Snapshot?
    private(set) var commits: [UInt64] = []

    func publish(_ accepted: Activation.Snapshot) {
        published = accepted
        commits.append(accepted.generation.manifest.generationID)
    }
}

/// Return the first load normally. Hold the same request's reload even across cancellation.
private actor SectorReloadGate {
    private var loaded = false
    private var released = false
    private var pending: CheckedContinuation<Void, Never>?
    private(set) var returnedAfterCancellation = false

    func deliver(_ generation: Activation.Generation, started: XCTestExpectation) async -> Activation.Generation {
        guard loaded else {
            loaded = true
            return generation
        }
        if !released {
            await withCheckedContinuation { continuation in
                pending = continuation
                started.fulfill()
            }
        }
        returnedAfterCancellation = Task.isCancelled
        return generation
    }

    func release() {
        released = true
        pending?.resume()
        pending = nil
    }
}

final class NativeStreetMeshStreamTests: XCTestCase {
    func testFrameCostsConsumeLatestOnceAndIgnoreLateCompletions() {
        let costs = NativeStreetMeshStream.FrameCosts()
        XCTAssertNil(costs.take())
        costs.record(.init(startedAt: 10, updateNS: 1, gpuMS: 0.5))
        costs.record(.init(startedAt: 12, updateNS: 3, gpuMS: 1.5))
        costs.record(.init(startedAt: 11, updateNS: 2, gpuMS: 1))
        let latest = costs.take()
        XCTAssertEqual(latest?.startedAt, 12)
        XCTAssertEqual(latest?.updateNS, 3)
        XCTAssertEqual(latest?.gpuMS, 1.5)
        costs.record(.init(startedAt: 12, updateNS: 5, gpuMS: 2))
        XCTAssertNil(costs.take())
        costs.record(.init(startedAt: 13, updateNS: 4, gpuMS: 0))
        XCTAssertEqual(costs.take()?.gpuMS, 0)
        XCTAssertNil(costs.take())
    }

    func testNativeSectorActivationWaitsForAdmissionAndRetiresPreviousFrame() async throws {
        try await Self.checkSectorActivation()
    }

    @MainActor
    private static func checkSectorActivation() async throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        typealias Handle = SceneMeshResourceTable.Handle
        let first = Handle(rawValue: 1), second = Handle(rawValue: 2), third = Handle(rawValue: 3)
        let spare = Handle(rawValue: 4)
        let vertices = [
            SceneMesh.Vertex(position: [-0.8, 1, 0], normal: [0, 0, 1]),
            SceneMesh.Vertex(position: [0.8, 1, 0], normal: [0, 0, 1]),
            SceneMesh.Vertex(position: [0, 3, 0], normal: [0, 0, 1]),
        ]
        let red = try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0, 1, 2], linearColor: [1, 0, 0]))
        let blue = try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0, 1, 2], linearColor: [0, 0, 1]))
        let green = try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0, 1, 2], linearColor: [0, 1, 0]))
        let table = try XCTUnwrap(SceneMeshResourceTable([.init(handle: first, mesh: red), .init(handle: spare, mesh: red)]))
        let cost = SceneMeshResourceTable.logicalBytes(for: red)
        let origin = try XCTUnwrap(WorldPosition(meters: [1e12, 0, 0]))
        let origins = [origin, try XCTUnwrap(origin.offset(by: [4, 0, 0])), try XCTUnwrap(origin.offset(by: [8, 0, 0]))]
        @Sendable func prepare(_ id: UInt64, _ handle: Handle) throws -> Activation.Snapshot {
            let point = origins[Int(id) - 1]
            let bounds = try XCTUnwrap(WorldSectorLocalBounds(minimum: [-3, -1, -4], maximum: [3, 3, 1]))
            let manifest = try WorldSectorManifest(sectorID: 7, generationID: id, origin: point,
                                                   localBounds: bounds, residentBytes: cost)
            let collision = try SectorCollisionFixture(origin: point, blocked: id == 2, retired: nil)
            let cells = id == 3 ? [true, false, true, true, true, true] : [true, id == 1, true]
            let tile = try XCTUnwrap(WalkabilityTile(version: 1, width: 3, height: cells.count / 3, walkable: cells))
            let payload = try Activation.Generation(
                manifest: manifest, render: .init(manifest: manifest, payload: handle),
                collision: .init(manifest: manifest, payload: collision), walkability: .init(manifest: manifest, payload: tile)
            )
            let request = Activation.Stream.Request(id: 7, origin: point, residentBytes: cost, generationID: id)
            return try XCTUnwrap(Activation.Snapshot(payload, for: request, relativeTo: point, maximumAxisOffsetMeters: 4))
        }
        func view(_ handle: Handle) throws -> BoxSceneSnapshot {
            let placement = try XCTUnwrap(BoxSceneSnapshot.MeshPlacement(translation: .zero, resource: handle))
            return try XCTUnwrap(BoxSceneSnapshot(eye: [0, 3, 8], target: [0, 1.5, -8], boxes: [], meshPlacements: [placement]))
        }
        let views = try [first: view(first), second: view(second), third: view(third)]
        let originalView = try XCTUnwrap(views[first])
        let source = NativeMeshFixture()
        source.proposed = try prepare(1, first)
        let options = NativeStreetScene.MeshStreaming(budgetBytes: 2 * cost) { _, _ in source.change }
        let scene = try XCTUnwrap(NativeStreetScene(meshTable: table, snapshot: originalView, sectorStreaming: options) { _ in
            guard let proposed = source.proposed, let candidate = views[proposed.generation.render.payload] else { return nil }
            return .init(view: candidate, sector: proposed) { source.publish($0) }
        })
        let session = NativeStreetSceneSession(scene: scene)
        let host = Application(layout: .testStreet, title: "Sector activation", presentation: nil,
                               decoration: nil, pointLight: nil, explicitScene: scene)
        let renderer = try host.makeRenderer(device: device)
        let stream = try NativeStreetMeshStream(renderer: renderer, layout: .testStreet, table: table, streaming: options)
        let encoder = try NativeStreetPassEncoder(path: .directSDR, device: device)
        let plan = try XCTUnwrap(OffscreenFramePlan(width: 128, height: 128, maximumBufferBytes: device.maxBufferLength,
                                                    budgetBytes: 1024 * 1024))
        let targets = try StreetOffscreenBindings.allocate(plan: plan, device: device)
        let pending = try StreetOffscreenBindings.allocate(plan: plan, device: device)
        let idle = NativeStreetSceneInput(elapsedSeconds: 0)
        var observations: [String] = []

        @MainActor func advance(_ result: NativeStreetSceneSession.AdvanceResult, expecting id: UInt64) throws
        -> NativeStreetFrameInput {
            let step = session.advanceFrame(liveInput: idle, meshStream: stream)
            XCTAssertEqual(step.result, result)
            let active = try XCTUnwrap(source.published)
            XCTAssertTrue(session.activeSector?.owner === active)
            let sector = active.generation
            let ids = [sector.render.revision.generationID, sector.collision.revision.generationID,
                       sector.walkability.revision.generationID]
            XCTAssertEqual(ids, [id, id, id])
            let index = Int(id) - 1
            let handle = [first, second, third][index]
            XCTAssertEqual(active.frameOrigin, origins[index])
            XCTAssertEqual(sector.manifest.origin, active.frameOrigin)
            XCTAssertEqual(sector.render.payload, handle)
            XCTAssertEqual(session.snapshot, views[handle])
            if case let .explicit(frame, _) = step.frame {
                XCTAssertEqual(frame, session.snapshot)
            } else {
                XCTFail("Sector admission must produce an explicit frame")
            }
            let collision = sector.collision.payload
            let hit = try collision.world.castDynamic(collision.probe, displacement: [4, 0, 0])
            let route = sector.walkability.payload.route(from: [0, 0], to: [2, 0], maximumExpansions: 6)
            if id == 1 {
                XCTAssertNil(hit)
                XCTAssertEqual(route, .path([[0, 0], [1, 0], [2, 0]]))
            } else if id == 2 {
                XCTAssertEqual(try XCTUnwrap(hit).fraction, 0.25, accuracy: 0.03)
                XCTAssertEqual(route, .unreachable)
            } else {
                XCTAssertNil(hit)
                XCTAssertEqual(route, .path([[0, 0], [0, 1], [1, 1], [2, 1], [2, 0]]))
            }
            observations.append("\(ids)/\(active.frameOrigin.meters.x)/hit=\(hit != nil)/\(route)")
            return step.frame
        }

        @MainActor func submit(_ input: NativeStreetFrameInput, to output: StreetOffscreenBindings,
                               gate: (any MTLSharedEvent)? = nil) throws -> any MTLCommandBuffer {
            let attachments = try XCTUnwrap(NativeStreetFrameAttachments(pass: output.makeScenePass(),
                                                                          drawableTexture: output.output, device: device))
            let command = try XCTUnwrap(renderer.queue.makeCommandBuffer())
            if let gate { command.encodeWaitForEvent(gate, value: 1) }
            XCTAssertEqual(encoder.encode(renderer: renderer, input: input, frame: attachments,
                                          slot: 0, command: command, elapsed: nil), .scene)
            try output.encodeReadback(command)
            try stream.trackSubmission(command, retaining: session.activeSector)
            command.commit()
            return command
        }
        func pixels(_ command: any MTLCommandBuffer, _ output: StreetOffscreenBindings) -> Data {
            command.waitUntilCompleted()
            XCTAssertEqual(command.status, .completed)
            return Data(bytes: output.readback.contents(), count: plan.readbackBytes)
        }
        @MainActor func originalPixels(_ result: NativeStreetSceneSession.AdvanceResult) throws -> Data {
            try pixels(submit(advance(result, expecting: 1), to: targets), targets)
        }

        let baseline = try originalPixels(.updated)
        XCTAssertGreaterThan(Set(baseline).count, 12)
        let firstOwner = WeakSectorReference(source.published)
        source.proposed = nil
        XCTAssertEqual(try originalPixels(.unchanged), baseline)
        source.proposed = try prepare(2, first)
        XCTAssertEqual(try originalPixels(.rejectedResource), baseline)

        let request = Activation.Stream.Request(id: 7, origin: origins[1], residentBytes: cost, generationID: 2)
        let reload = SectorReloadGate()
        let started = XCTestExpectation(description: "Generation 2 reload prepared")
        let loads = try XCTUnwrap(Activation.Generation.makeValidatedStream(
            maximumSectors: 1, maximumSectorBytes: cost, maximumResidentBytes: cost, maximumConcurrentLoads: 1
        ) { request in
            let payload = try prepare(request.generationID, second).generation
            return await reload.deliver(payload, started: started)
        })
        func loadedCandidate() async throws -> Activation.Snapshot? {
            guard let payload = await loads.payload(for: request) else { return nil }
            return try XCTUnwrap(Activation.Snapshot(payload, for: request, relativeTo: request.origin,
                                                      maximumAxisOffsetMeters: 4))
        }
        try await loads.update([request])
        await loads.waitForLoads()
        source.proposed = try await loadedCandidate()
        XCTAssertNotNil(source.proposed)
        XCTAssertEqual(try originalPixels(.rejectedResource), baseline)
        let install = NativeStreetScene.MeshStreaming.Change.add(.init(handle: second, mesh: blue))
        source.change = install
        XCTAssertEqual(try originalPixels(.rejectedResource), baseline)
        XCTAssertEqual(stream.lastChange, .rejected(.meshBudgetExceeded))
        XCTAssertEqual(source.commits, [1])

        // Keep the staged candidate. A second attempt to load it goes obsolete before returning.
        try await loads.update([])
        defer { Task { await reload.release() } }
        try await loads.update([request])
        let ready = await XCTWaiter.fulfillment(of: [started], timeout: 10)
        XCTAssertEqual(ready, .completed)
        try await loads.update([])
        let heldUsage = await loads.usage
        XCTAssertEqual(heldUsage.loadingBytes, cost)

        // Each event controls one submitted frame. Retire each owner while its successor is blocked.
        let firstGate = try XCTUnwrap(device.makeSharedEvent())
        let secondGate = try XCTUnwrap(device.makeSharedEvent())
        let thirdGate = try XCTUnwrap(device.makeSharedEvent())
        defer {
            firstGate.signaledValue = 1
            secondGate.signaledValue = 1
            thirdGate.signaledValue = 1
        }
        source.change = .evict(spare)
        let old = try submit(advance(.rejectedResource, expecting: 1), to: pending, gate: firstGate)
        source.change = install
        let acceptedFrame = try advance(.updated, expecting: 2)
        XCTAssertEqual(stream.lastChange, .added)
        XCTAssertEqual(source.commits, [1, 2])
        XCTAssertTrue(source.published === source.proposed)
        let secondOwner = WeakSectorReference(source.published)
        source.proposed = nil
        source.change = .evict(first)
        _ = try advance(.unchanged, expecting: 2)
        XCTAssertEqual(stream.lastChange, .evicted)
        let middle = try submit(acceptedFrame, to: targets, gate: secondGate)
        XCTAssertNotNil(firstOwner.value)
        XCTAssertNotEqual(old.status, .completed)
        XCTAssertEqual(stream.logicalMeshBytesInUse(), 2 * cost)

        // The held first draw leaves no space for optional detail. The active
        // sector must still advance normally and report the optional rejection.
        let limits = try XCTUnwrap(ResourceResidencyBudgetLimits(
            maximumDecodePeakEstimatedBytes: 0, maximumStagingEstimatedBytes: 0,
            maximumResidentEstimatedBytes: 3 * cost, maximumInFlightRetirementEstimatedBytes: cost,
            maximumTotalEstimatedBytes: 3 * cost, maximumTotalLogicalBytes: 3 * cost, maximumLiveLeaseCount: 3))
        var policy = ResourcePressurePolicy(configuration: try XCTUnwrap(.init(
            budgetLimits: limits, engineEstimateThresholds: try XCTUnwrap(.init(
                lowWaterBytes: 0, warningBytes: UInt64(cost), criticalBytes: UInt64(2 * cost))),
            maximumOptionalAdmissionEstimatedBytes: UInt64(cost), maximumResidencyReductionEstimatedBytes: UInt64(cost),
            minimumRecoverySamples: 1, recoveryCooldownNanoseconds: 0)))
        let pressure = policy.evaluate(.init(residency: ResourceResidencyBudget(limits: limits).snapshot,
                                             systemPressure: .normal, monotonicTimeNanoseconds: 1))
        let details = try XCTUnwrap(SceneMeshResourceTable([.init(handle: spare, mesh: red)]))
        source.change = .optionalDetails(details, pressure)
        _ = try advance(.unchanged, expecting: 2)
        XCTAssertEqual(stream.lastChange, .rejected(.meshBudgetExceeded))
        XCTAssertEqual(stream.installedHandles, [second])

        source.proposed = try prepare(3, third)
        source.change = .add(.init(handle: third, mesh: green))
        _ = try advance(.rejectedResource, expecting: 2)
        XCTAssertEqual(stream.lastChange, .rejected(.meshBudgetExceeded))
        firstGate.signaledValue = 1
        XCTAssertEqual(pixels(old, pending), baseline)
        XCTAssertNotEqual(middle.status, .completed)
        XCTAssertNil(firstOwner.value)
        XCTAssertEqual(stream.logicalMeshBytesInUse(), cost)

        let finalFrame = try advance(.updated, expecting: 3)
        XCTAssertEqual(stream.lastChange, .added)
        XCTAssertTrue(source.published === source.proposed)
        source.proposed = nil
        source.change = nil
        // An installed handle alone would admit a rollback. Exercise the same stream lookup
        // that supplied the good candidate before removing that handle.
        XCTAssertEqual(stream.installedHandles, [second, third])
        await reload.release()
        await loads.waitForLoads()
        let cancelled = await reload.returnedAfterCancellation
        XCTAssertTrue(cancelled)
        let drained = await loads.usage
        XCTAssertEqual(drained.loadingBytes, 0)
        XCTAssertEqual(drained.residentBytes, 0)
        source.proposed = try await loadedCandidate()
        XCTAssertNil(source.proposed)
        _ = try advance(.unchanged, expecting: 3)
        source.change = .evict(second)
        _ = try advance(.unchanged, expecting: 3)
        XCTAssertEqual(stream.lastChange, .evicted)
        let last = try submit(finalFrame, to: pending, gate: thirdGate)
        XCTAssertNotNil(secondOwner.value)
        XCTAssertNotEqual(middle.status, .completed)
        XCTAssertEqual(stream.logicalMeshBytesInUse(), 2 * cost)
        secondGate.signaledValue = 1
        let updated = pixels(middle, targets)
        XCTAssertNotEqual(last.status, .completed)
        XCTAssertNil(secondOwner.value)
        XCTAssertEqual(stream.logicalMeshBytesInUse(), cost)
        thirdGate.signaledValue = 1
        let final = pixels(last, pending)
        XCTAssertNotEqual(updated, baseline)
        XCTAssertNotEqual(final, updated)
        XCTAssertNotEqual(final, baseline)
        XCTAssertEqual(stream.logicalMeshBytesInUse(), cost)

        // Even a directly re-proposed stale snapshot must fail after its handle retires.
        source.change = nil
        source.proposed = try prepare(2, second)
        let rejected = try submit(advance(.rejectedResource, expecting: 3), to: targets)
        XCTAssertEqual(pixels(rejected, targets), final)
        XCTAssertEqual(source.commits, [1, 2, 3])
        let revision = ProcessInfo.processInfo.environment["GITHUB_SHA"] ?? "local"
        let changes = [zip(baseline, updated), zip(updated, final)].map { $0.filter { $0.0 != $0.1 }.count }
        print("Native sector activation revision=\(revision) device=\(device.name) observations=\(observations) "
              + "commits=\(source.commits) changedBytes=\(changes) cancelledReload=\(cancelled) "
              + "loadingBytes=\(heldUsage.loadingBytes)->\(drained.loadingBytes) "
              + "retired=\([firstOwner.value == nil, secondOwner.value == nil]) finalMeshBytes=\(stream.logicalMeshBytesInUse())")
    }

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
            let source = NativeMeshFixture()
            let options = NativeStreetScene.MeshStreaming(budgetBytes: 2 * table.estimatedLogicalBytes) { _, _ in
                source.change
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
            source.change = .evict(first)
            XCTAssertEqual(stream.advance(reducer, input: idle), .unchanged)
            XCTAssertEqual(stream.lastChange, .stillReferenced)
            source.change = nil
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
            source.change = .add(.init(handle: second, mesh: blue))
            XCTAssertEqual(stream.advance(reducer, input: forward), .updated)
            XCTAssertEqual(stream.lastChange, .added)
            source.change = .evict(first)
            XCTAssertEqual(stream.advance(reducer, input: backward), .rejectedResource)
            XCTAssertEqual(stream.lastChange, .evicted)
            XCTAssertEqual(reducer.snapshot, secondView)
            source.change = .add(.init(handle: third, mesh: red))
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
            let streaming = NativeStreetScene.MeshStreaming(budgetBytes: maximumBytes) { _, _ in nil }
            XCTAssertThrowsError(try NativeStreetMeshStream(renderer: renderer, layout: layout, table: initial,
                                                           streaming: streaming, manualPreview: preview)) {
                guard case RenderError.badCommand = $0 else { return XCTFail("Expected conflicting ownership") }
            }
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
