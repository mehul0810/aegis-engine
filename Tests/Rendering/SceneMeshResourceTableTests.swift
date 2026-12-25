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
        let largeEntry = SceneMeshResourceTable.Entry(handle: .init(rawValue: 1), mesh: large)
        XCTAssertNil(SceneMeshResourceTable([largeEntry]))
        let configured = try XCTUnwrap(SceneMeshResourceTable([largeEntry],
                                                               logicalByteBudget: 9 * 1024 * 1024))
        XCTAssertGreaterThan(configured.estimatedLogicalBytes, SceneMeshResourceTable.maximumLogicalBytes)
    }

    func testTableFitsWithinBytesLeftAfterChargingAnOlderTable() throws {
        let mesh = try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0, 1, 2], linearColor: [1, 0, 0]))
        let oldEntry = SceneMeshResourceTable.Entry(handle: .init(rawValue: 1), mesh: mesh)
        let newEntry = SceneMeshResourceTable.Entry(handle: .init(rawValue: 2), mesh: mesh)
        let previous = try XCTUnwrap(SceneMeshResourceTable([oldEntry]))
        let charge = previous.estimatedLogicalBytes
        XCTAssertEqual(previous.logicalByteBudget, SceneMeshResourceTable.maximumLogicalBytes)
        let totalBudget = charge * 2
        let remaining = totalBudget - charge
        let accepted = try XCTUnwrap(SceneMeshResourceTable([newEntry], logicalByteBudget: remaining))
        XCTAssertEqual(accepted.estimatedLogicalBytes, remaining)
        XCTAssertEqual(accepted.logicalByteBudget, remaining)
        XCTAssertNil(SceneMeshResourceTable([newEntry], logicalByteBudget: remaining - 1))
        XCTAssertNil(SceneMeshResourceTable([oldEntry, newEntry], logicalByteBudget: remaining))
        XCTAssertNil(SceneMeshResourceTable([], logicalByteBudget: -1))
        XCTAssertNotNil(SceneMeshResourceTable([], logicalByteBudget: 0))
    }

    private func meshBudget(_ bytes: Int, retirement: Int? = nil) throws -> ResourceResidencyBudget {
        ResourceResidencyBudget(limits: try XCTUnwrap(ResourceResidencyBudgetLimits(
            maximumDecodePeakEstimatedBytes: 0, maximumStagingEstimatedBytes: 0,
            maximumResidentEstimatedBytes: bytes, maximumInFlightRetirementEstimatedBytes: retirement ?? bytes,
            maximumTotalEstimatedBytes: bytes, maximumTotalLogicalBytes: bytes, maximumLiveLeaseCount: 16)))
    }

    func testPerHandleGenerationGuardsRejectStaleReuseAndPreserveNeighbors() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let red = try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0, 1, 2], linearColor: [1, 0, 0]))
        let blue = try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0, 1, 2], linearColor: [0, 0, 1]))
        let a = SceneMeshResourceTable.Entry(handle: .init(rawValue: 1), mesh: red)
        let b = SceneMeshResourceTable.Entry(handle: .init(rawValue: 2), mesh: red)
        let candidate = SceneMeshResourceTable.Entry(handle: a.handle, mesh: blue)
        let table = try XCTUnwrap(SceneMeshResourceTable([a, b]))
        let session = try StreetMeshReplacementSession(device: device, layout: .testStreet, table: table,
                                                       budgetBytes: table.estimatedLogicalBytes * 2)
        let firstA = try XCTUnwrap(session.meshGeneration(for: a.handle))
        let firstB = try XCTUnwrap(session.meshGeneration(for: b.handle))
        let revision = session.meshRevision
        try session.replaceMesh(with: candidate, expectingGeneration: firstA)
        XCTAssertFalse(session.matches(firstA))
        XCTAssertTrue(session.matches(firstB))
        XCTAssertFalse(session.matches(revision))
        let updatedA = try XCTUnwrap(session.meshGeneration(for: a.handle))
        let liveBytes = session.logicalBytesInUse()

        // The unchanged neighbor is valid for its own work, never for another handle.
        XCTAssertThrowsError(try session.evictMesh(a.handle, expectingGeneration: firstB)) {
            XCTAssertEqual($0 as? StreetMeshReplacementSession.Rejection, .staleRevision)
        }
        XCTAssertThrowsError(try session.replaceMesh(with: candidate, expectingGeneration: firstA)) {
            XCTAssertEqual($0 as? StreetMeshReplacementSession.Rejection, .staleRevision)
        }
        XCTAssertThrowsError(try session.replace(with: table, expecting: revision)) {
            XCTAssertEqual($0 as? StreetMeshReplacementSession.Rejection, .staleRevision)
        }
        XCTAssertEqual(session.logicalBytesInUse(), liveBytes)
        XCTAssertTrue(session.matches(updatedA))
        try session.evictMesh(b.handle, expectingGeneration: firstB)
        XCTAssertNil(session.meshGeneration(for: b.handle))
        XCTAssertTrue(session.matches(updatedA))
        XCTAssertThrowsError(try session.addMesh(b, expecting: revision)) {
            XCTAssertEqual($0 as? StreetMeshReplacementSession.Rejection, .staleRevision)
        }
        try session.addMesh(b, expecting: session.meshRevision)
        let replacementB = try XCTUnwrap(session.meshGeneration(for: b.handle))
        XCTAssertFalse(session.matches(firstB))
        XCTAssertTrue(session.matches(replacementB))
        XCTAssertThrowsError(try session.evictMesh(b.handle, expectingGeneration: firstB)) {
            XCTAssertEqual($0 as? StreetMeshReplacementSession.Rejection, .staleRevision)
        }
        try session.replace(with: table, expecting: session.meshRevision)
        XCTAssertFalse(session.matches(updatedA))
        XCTAssertFalse(session.matches(replacementB))
    }

    func testUploadPressureRollsBackBeforeMutationAndReturnsStaging() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let mesh = try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0, 1, 2], linearColor: [1, 0, 0]))
        let entry = SceneMeshResourceTable.Entry(handle: .init(rawValue: 1), mesh: mesh)
        let table = try XCTUnwrap(SceneMeshResourceTable([entry]))
        let cost = table.estimatedLogicalBytes
        let scratch = SceneMeshResourceTable.estimatedUploadBytes(for: mesh)
        let ledger = ResourceResidencyBudget(limits: try XCTUnwrap(.init(
            maximumDecodePeakEstimatedBytes: 0, maximumStagingEstimatedBytes: scratch,
            maximumResidentEstimatedBytes: 2 * cost, maximumInFlightRetirementEstimatedBytes: cost,
            maximumTotalEstimatedBytes: 2 * cost + scratch, maximumTotalLogicalBytes: 2 * cost,
            maximumLiveLeaseCount: 4)))
        let charged = table.withUploadBudget(ledger)
        let held = try ledger.admit(try XCTUnwrap(.init(logicalByteCount: 0, estimatedByteCount: 1)), to: .staging)
        XCTAssertThrowsError(try StreetMeshReplacementSession(device: device, layout: .testStreet, table: charged,
                                                              budgetBytes: 2 * cost, residencyBudget: ledger)) {
            XCTAssertEqual($0 as? ResourceResidencyBudgetError,
                           .phaseBudgetExceeded(phase: .staging, requiredEstimatedByteCount: scratch + 1,
                                                limit: scratch))
        }
        XCTAssertEqual(ledger.snapshot.liveLeaseCount, 1)
        XCTAssertTrue(ledger.release(held))
        let session = try StreetMeshReplacementSession(device: device, layout: .testStreet, table: charged,
                                                       budgetBytes: 2 * cost, residencyBudget: ledger)
        XCTAssertEqual(ledger.snapshot.staging.peakEstimatedByteCount, scratch)
        XCTAssertEqual(ledger.snapshot.currentEstimatedByteCount, cost)
        let block = try ledger.admit(try XCTUnwrap(.init(logicalByteCount: 0, estimatedByteCount: 1)), to: .staging)
        let extra = SceneMeshResourceTable.Entry(handle: .init(rawValue: 2), mesh: mesh)
        XCTAssertThrowsError(try session.addMesh(extra))
        XCTAssertThrowsError(try session.replaceMesh(with: entry))
        XCTAssertEqual(session.installedHandles, [entry.handle])
        XCTAssertEqual(ledger.snapshot.currentEstimatedByteCount, cost + 1)
        XCTAssertTrue(ledger.release(block))
        try session.addMesh(extra)
        XCTAssertEqual(ledger.snapshot.peakEstimatedByteCount, 2 * cost + scratch)
        XCTAssertEqual(ledger.snapshot.staging.estimatedByteCount, 0)
        XCTAssertEqual(session.installedHandles, [entry.handle, extra.handle])
    }

    func testOptionalDetailProtectsActiveViewAndRetiresPendingCharge() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let mesh = try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0, 1, 2], linearColor: [1, 0, 0]))
        let entries = (1...3).map { SceneMeshResourceTable.Entry(handle: .init(rawValue: $0), mesh: mesh) }
        let table = try XCTUnwrap(SceneMeshResourceTable(entries))
        let cost = SceneMeshResourceTable.logicalBytes(for: mesh)
        let ledger = try meshBudget(cost * 4)
        let session = try StreetMeshReplacementSession(device: device, layout: .testStreet, table: table,
                                                        budgetBytes: cost * 4, residencyBudget: ledger)
        let placement = try XCTUnwrap(BoxSceneSnapshot.MeshPlacement(translation: .zero, resource: entries[2].handle))
        let view = try XCTUnwrap(BoxSceneSnapshot(eye: [0, 3, 8], target: [0, 1.5, -8], boxes: [],
                                                  meshPlacements: [placement]))
        var policy = ResourcePressurePolicy(configuration: try XCTUnwrap(.init(
            budgetLimits: ledger.limits, engineEstimateThresholds: try XCTUnwrap(.init(
                lowWaterBytes: UInt64(cost * 2), warningBytes: UInt64(cost * 4 - 1), criticalBytes: UInt64(cost * 4))),
            maximumOptionalAdmissionEstimatedBytes: UInt64(cost), maximumResidencyReductionEstimatedBytes: UInt64(cost),
            minimumRecoverySamples: 2, recoveryCooldownNanoseconds: 10)))
        func adjust(_ level: ResourcePressurePolicy.SystemPressure?, _ time: UInt64) throws
            -> StreetMeshReplacementSession.OptionalChange {
            let decision = policy.evaluate(.init(residency: ledger.snapshot, systemPressure: level,
                                                 monotonicTimeNanoseconds: time))
            return try session.adjustOptionalMeshes(table, protecting: view, pressure: decision)
        }
        let gate = try XCTUnwrap(device.makeSharedEvent())
        defer { gate.signaledValue = 1 }
        let pending = try XCTUnwrap(session.makeCommandBuffer())
        pending.encodeWaitForEvent(gate, value: 1)
        try session.trackSubmission(pending)
        pending.commit()
        XCTAssertEqual(try adjust(.critical, 0), .evicted(entries[1].handle))
        XCTAssertEqual(session.installedHandles, [entries[0].handle, entries[2].handle])
        XCTAssertEqual(ledger.snapshot.inFlightRetirement.logicalByteCount, cost)
        XCTAssertThrowsError(try adjust(.warning, 1)) {
            XCTAssertEqual($0 as? StreetMeshReplacementSession.Rejection, .retiredGenerationBusy)
        }
        gate.signaledValue = 1
        pending.waitUntilCompleted()
        XCTAssertEqual(pending.status, .completed)
        XCTAssertEqual(session.logicalBytesInUse(), 2 * cost)
        XCTAssertEqual(try adjust(nil, 2), .unchanged)
        XCTAssertEqual(try adjust(.normal, 5), .unchanged)
        XCTAssertEqual(try adjust(.normal, 10), .restored(entries[1].handle))
        XCTAssertEqual(ledger.snapshot.resident.logicalByteCount, 3 * cost)
        XCTAssertEqual(try adjust(.normal, 11), .unchanged)
    }

    func testSharedBudgetRejectsPartialTableAndRecoversWhenOtherOwnerReleases() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let mesh = try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0, 1, 2], linearColor: [1, 0, 0]))
        let entries = (1...2).map { SceneMeshResourceTable.Entry(handle: .init(rawValue: $0), mesh: mesh) }
        let one = try XCTUnwrap(SceneMeshResourceTable([entries[0]]))
        let two = try XCTUnwrap(SceneMeshResourceTable(entries))
        let charge = one.estimatedLogicalBytes
        let shared = try meshBudget(2 * charge)
        let first = try StreetMeshReplacementSession(device: device, layout: .testStreet, table: one,
                                                      budgetBytes: 2 * charge, residencyBudget: shared)
        XCTAssertThrowsError(try StreetMeshReplacementSession(device: device, layout: .testStreet, table: two,
                                                              budgetBytes: 2 * charge, residencyBudget: shared)) {
            XCTAssertEqual($0 as? StreetMeshReplacementSession.Rejection, .meshBudgetExceeded)
        }
        XCTAssertEqual(shared.snapshot.liveLeaseCount, 1)
        let second = try StreetMeshReplacementSession(device: device, layout: .testStreet, table: one,
                                                       budgetBytes: 2 * charge, residencyBudget: shared)
        XCTAssertThrowsError(try first.addMesh(entries[1]))
        XCTAssertEqual(first.installedHandles, [entries[0].handle])
        try second.evictMesh(entries[0].handle)
        try first.addMesh(entries[1])
        XCTAssertEqual(shared.snapshot.currentLogicalByteCount, 2 * charge)
        try first.evictMesh(entries[0].handle)
        try first.evictMesh(entries[1].handle)
        XCTAssertEqual(shared.snapshot.liveLeaseCount, 0)
    }

    func testRetirementRejectionKeepsOldPixelsAndReturnsCandidateCharge() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let handle = SceneMeshResourceTable.Handle(rawValue: 1)
        let red = try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0, 1, 2], linearColor: [1, 0, 0]))
        let blue = try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0, 1, 2], linearColor: [0, 0, 1]))
        let table = try XCTUnwrap(SceneMeshResourceTable([.init(handle: handle, mesh: red)]))
        let charge = table.estimatedLogicalBytes
        let shared = try meshBudget(2 * charge, retirement: charge - 1)
        let session = try StreetMeshReplacementSession(device: device, layout: .testStreet, table: table,
                                                        budgetBytes: 2 * charge, residencyBudget: shared)
        let plan = try XCTUnwrap(OffscreenFramePlan(width: 128, height: 128, maximumBufferBytes: device.maxBufferLength,
                                                    budgetBytes: 1024 * 1024))
        let targets = try StreetOffscreenBindings.allocate(plan: plan, device: device)
        let placement = try XCTUnwrap(BoxSceneSnapshot.MeshPlacement(translation: .zero, resource: handle))
        let scene = try XCTUnwrap(BoxSceneSnapshot(eye: [0, 3, 8], target: [0, 1.5, -8],
                                                   boxes: [], meshPlacements: [placement]))
        let gate = try XCTUnwrap(device.makeSharedEvent())
        defer { gate.signaledValue = 1 }
        let pending = try XCTUnwrap(session.makeCommandBuffer())
        pending.encodeWaitForEvent(gate, value: 1)
        try session.submit(scene, to: targets, command: pending)
        let candidate = SceneMeshResourceTable.Entry(handle: handle, mesh: blue)
        XCTAssertThrowsError(try session.replaceMesh(with: candidate)) {
            XCTAssertEqual($0 as? StreetMeshReplacementSession.Rejection, .meshBudgetExceeded)
        }
        XCTAssertThrowsError(try session.evictMesh(handle))
        XCTAssertEqual(shared.snapshot.resident.estimatedByteCount, charge)
        XCTAssertEqual(shared.snapshot.inFlightRetirement.estimatedByteCount, 0)
        XCTAssertEqual(shared.snapshot.liveLeaseCount, 1)
        XCTAssertEqual(session.installedHandles, [handle])
        gate.signaledValue = 1
        pending.waitUntilCompleted()
        XCTAssertEqual(pending.status, .completed)
        let original = Data(bytes: targets.readback.contents(), count: plan.readbackBytes)
        func read() throws -> Data {
            let command = try XCTUnwrap(session.makeCommandBuffer())
            try session.submit(scene, to: targets, command: command)
            command.waitUntilCompleted()
            XCTAssertEqual(command.status, .completed)
            return Data(bytes: targets.readback.contents(), count: plan.readbackBytes)
        }
        XCTAssertEqual(try read(), original)
        try session.replaceMesh(with: candidate)
        XCTAssertNotEqual(try read(), original)
        XCTAssertEqual(shared.snapshot.currentLogicalByteCount, charge)
    }

    func testRendererAndPendingCommandKeepTheirChargesAfterSessionCloses() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let mesh = try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0, 1, 2], linearColor: [1, 0, 0]))
        let entries = (1...2).map { SceneMeshResourceTable.Entry(handle: .init(rawValue: $0), mesh: mesh) }
        let table = try XCTUnwrap(SceneMeshResourceTable(entries))
        let charge = SceneMeshResourceTable.logicalBytes(for: mesh)
        let shared = try meshBudget(2 * charge)
        var renderer: StreetRenderer? = try StreetRenderer(device: device, color: ToneMapPass.outputFormat,
                                                            layout: .testStreet, meshTable: table.enablingOffscreenReplacement())
        var session: StreetMeshReplacementSession? = try StreetMeshReplacementSession(
            renderer: XCTUnwrap(renderer), layout: .testStreet, table: table,
            budgetBytes: 2 * charge, residencyBudget: shared)
        let gate = try XCTUnwrap(device.makeSharedEvent())
        defer { gate.signaledValue = 1 }
        let pending = try XCTUnwrap(session?.makeCommandBuffer())
        pending.encodeWaitForEvent(gate, value: 1)
        try session?.trackSubmission(pending)
        pending.commit()
        try session?.evictMesh(entries[0].handle)
        session = nil
        XCTAssertEqual(shared.snapshot.inFlightRetirement.logicalByteCount, charge)
        XCTAssertEqual(shared.snapshot.resident.logicalByteCount, charge)
        gate.signaledValue = 1
        pending.waitUntilCompleted()
        XCTAssertEqual(pending.status, .completed)
        XCTAssertEqual(shared.snapshot.inFlightRetirement.logicalByteCount, 0)
        withExtendedLifetime(renderer) { XCTAssertEqual(shared.snapshot.currentLogicalByteCount, charge) }
        renderer = nil
        XCTAssertEqual(shared.snapshot.liveLeaseCount, 0)
    }

    func testAddedAndEvictedMeshesRespectPendingDrawsAndBudget() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let mesh = try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0, 1, 2], linearColor: [1, 0, 0]))
        let entries = (1...3).map { SceneMeshResourceTable.Entry(handle: .init(rawValue: $0), mesh: mesh) }
        let one = try XCTUnwrap(SceneMeshResourceTable([entries[0]]))
        let charge = one.estimatedLogicalBytes
        let empty = try XCTUnwrap(SceneMeshResourceTable([], logicalByteBudget: 2 * charge))
        let shared = try meshBudget(2 * charge)
        let session = try StreetMeshReplacementSession(device: device, layout: .testStreet, table: empty,
                                                        budgetBytes: 2 * charge, residencyBudget: shared)
        typealias Rejection = StreetMeshReplacementSession.Rejection
        XCTAssertEqual(session.logicalBytesInUse(), 0)
        try session.addMesh(entries[0])
        XCTAssertThrowsError(try session.addMesh(entries[0])) {
            XCTAssertEqual($0 as? Rejection, .duplicateHandle)
        }

        let plan = try XCTUnwrap(OffscreenFramePlan(width: 128, height: 128, maximumBufferBytes: device.maxBufferLength,
                                                    budgetBytes: 1024 * 1024))
        let oldTargets = try StreetOffscreenBindings.allocate(plan: plan, device: device)
        let newTargets = try StreetOffscreenBindings.allocate(plan: plan, device: device)
        func scene(for entry: SceneMeshResourceTable.Entry) throws -> BoxSceneSnapshot {
            let placement = try XCTUnwrap(BoxSceneSnapshot.MeshPlacement(translation: .zero, resource: entry.handle))
            return try XCTUnwrap(BoxSceneSnapshot(eye: [0, 3, 8], target: [0, 1.5, -8],
                                                  boxes: [], meshPlacements: [placement]))
        }
        let firstScene = try scene(for: entries[0])
        let nextScene = try scene(for: entries[1])
        let gate = try XCTUnwrap(device.makeSharedEvent())
        defer { gate.signaledValue = 1 }
        let pending = try XCTUnwrap(session.makeCommandBuffer())
        pending.encodeWaitForEvent(gate, value: 1)
        try session.submit(firstScene, to: oldTargets, command: pending)
        try session.addMesh(entries[1])
        try session.evictMesh(entries[0].handle)
        XCTAssertEqual(shared.snapshot.inFlightRetirement.logicalByteCount, charge)
        XCTAssertEqual(shared.snapshot.resident.logicalByteCount, charge)
        XCTAssertEqual(session.logicalBytesInUse(), 2 * charge)
        XCTAssertThrowsError(try session.addMesh(entries[2])) {
            XCTAssertEqual($0 as? Rejection, .meshBudgetExceeded)
        }
        let next = try XCTUnwrap(session.makeCommandBuffer())
        XCTAssertTrue(next.commandQueue === pending.commandQueue)
        XCTAssertThrowsError(try session.submit(firstScene, to: newTargets, command: next)) {
            XCTAssertEqual($0 as? Rejection, .invalidFrame)
        }
        try session.submit(nextScene, to: newTargets, command: next)
        gate.signaledValue = 1
        next.waitUntilCompleted()
        pending.waitUntilCompleted()
        XCTAssertEqual(pending.status, .completed)
        XCTAssertEqual(next.status, .completed)
        let oldPixels = Data(bytes: oldTargets.readback.contents(), count: plan.readbackBytes)
        XCTAssertGreaterThan(Set(oldPixels).count, 12)
        XCTAssertEqual(oldPixels, Data(bytes: newTargets.readback.contents(), count: plan.readbackBytes))
        XCTAssertEqual(session.logicalBytesInUse(), charge)
        try session.addMesh(entries[2])
        XCTAssertThrowsError(try session.evictMesh(entries[0].handle)) {
            XCTAssertEqual($0 as? Rejection, .unknownHandle)
        }
        try session.evictMesh(entries[1].handle)
        try session.evictMesh(entries[2].handle)
        XCTAssertEqual(session.logicalBytesInUse(), 0)
    }

    func testTableBudgetBackpressurePreservesAdmittedMeshesAndAllowsRetry() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        func entry(_ id: UInt16, color: SIMD3<Float>) throws -> SceneMeshResourceTable.Entry {
            let mesh = try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0, 1, 2], linearColor: color))
            return .init(handle: .init(rawValue: id), mesh: mesh)
        }
        let stable = try entry(1, color: [0, 1, 0])
        let removable = try entry(2, color: [1, 0, 0])
        let candidate = try entry(3, color: [0, 0, 1])
        let charge = SceneMeshResourceTable.logicalBytes(for: candidate.mesh)
        let tableCap = 2 * charge
        let sessionCap = tableCap + 2 * charge
        let table = try XCTUnwrap(SceneMeshResourceTable([stable, removable], logicalByteBudget: tableCap))
        XCTAssertEqual(table.estimatedLogicalBytes, tableCap)
        let session = try StreetMeshReplacementSession(device: device, layout: .testStreet, table: table,
                                                        budgetBytes: sessionCap)
        let plan = try XCTUnwrap(OffscreenFramePlan(width: 128, height: 128, maximumBufferBytes: device.maxBufferLength,
                                                    budgetBytes: 1024 * 1024))
        let targets = try StreetOffscreenBindings.allocate(plan: plan, device: device)
        let left = try XCTUnwrap(BoxSceneSnapshot.MeshPlacement(translation: [-1.5, 0, 0], resource: stable.handle))
        let right = try XCTUnwrap(BoxSceneSnapshot.MeshPlacement(translation: [1.5, 0, 0], resource: removable.handle))
        let admitted = try XCTUnwrap(BoxSceneSnapshot.MeshPlacement(translation: right.translation,
                                                                   resource: candidate.handle))
        func read(_ placements: [BoxSceneSnapshot.MeshPlacement]) throws -> Data {
            let scene = try XCTUnwrap(BoxSceneSnapshot(eye: [0, 3, 8], target: [0, 1.5, -8],
                                                       boxes: [], meshPlacements: placements))
            let command = try XCTUnwrap(session.makeCommandBuffer())
            try session.submit(scene, to: targets, command: command)
            command.waitUntilCompleted()
            XCTAssertEqual(command.status, .completed)
            return Data(bytes: targets.readback.contents(), count: plan.readbackBytes)
        }

        let stablePixels = try read([left])
        XCTAssertNotEqual(stablePixels, try read([]), "The retained mesh must visibly render.")
        let originalPixels = try read([left, right])
        XCTAssertNotEqual(originalPixels, stablePixels, "The removable mesh must visibly render.")
        let before = session.logicalBytesInUse()
        XCTAssertLessThan(before + charge, sessionCap, "Only the table cap should block this candidate.")

        typealias Rejection = StreetMeshReplacementSession.Rejection
        XCTAssertThrowsError(try session.addMesh(candidate)) {
            XCTAssertEqual($0 as? Rejection, .meshBudgetExceeded)
        }
        let afterRejection = session.logicalBytesInUse()
        XCTAssertEqual(afterRejection, tableCap)
        XCTAssertEqual(session.installedHandles, Set([stable.handle, removable.handle]))
        XCTAssertEqual(try read([left, right]), originalPixels)

        try session.evictMesh(removable.handle)
        let afterEviction = session.logicalBytesInUse()
        XCTAssertEqual(afterEviction, charge)
        XCTAssertEqual(session.installedHandles, Set([stable.handle]))
        try session.addMesh(candidate)
        let afterRetry = session.logicalBytesInUse()
        XCTAssertEqual(afterRetry, tableCap)
        XCTAssertEqual(session.installedHandles, Set([stable.handle, candidate.handle]))
        XCTAssertEqual(try read([left]), stablePixels)
        let retryPixels = try read([left, admitted])
        XCTAssertNotEqual(retryPixels, stablePixels, "The newly admitted mesh must visibly render.")
        XCTAssertNotEqual(retryPixels, originalPixels, "The new handle must render its own material.")

        try session.evictMesh(candidate.handle)
        try session.evictMesh(stable.handle)
        let final = session.logicalBytesInUse()
        XCTAssertEqual(final, 0)
        let revision = ProcessInfo.processInfo.environment["GITHUB_SHA"] ?? "local"
        print("Mesh table budget fixture=registered-mesh-table-budget-v1 revision=\(revision) device=\(device.name) "
              + "resolution=128x128 tableCap=\(tableCap) sessionCap=\(sessionCap) "
              + "before=\(before) afterRejection=\(afterRejection) afterEviction=\(afterEviction) "
              + "afterRetry=\(afterRetry) final=\(final)")
    }

    func testSingleMeshReplacementPreservesQueueAndUntouchedResources() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let changed = SceneMeshResourceTable.Handle(rawValue: 1)
        let untouched = SceneMeshResourceTable.Handle(rawValue: 2)
        func textured(_ rgba: [UInt8], width: Int = 1) throws -> SceneMesh {
            let image = try XCTUnwrap(SceneMesh.BaseColor(width: width, height: 1, rgba: rgba))
            return try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0, 1, 2],
                                           linearColor: [1, 1, 1], baseColor: image))
        }
        let red = try textured([255, 0, 0, 255])
        let blue = try textured([0, 0, 255, 255])
        let oversized = try textured([255, 0, 0, 255, 0, 0, 255, 255], width: 2)
        let stable = try textured([0, 255, 0, 255])
        let table = try XCTUnwrap(SceneMeshResourceTable([.init(handle: changed, mesh: red),
                                                          .init(handle: untouched, mesh: stable)],
                                                         shareMaterialPipelines: true))
        let oldCharge = try XCTUnwrap(SceneMeshResourceTable([.init(handle: changed, mesh: red)])).estimatedLogicalBytes
        let budget = table.estimatedLogicalBytes + oldCharge
        let shared = try meshBudget(budget)
        let session = try StreetMeshReplacementSession(device: device, layout: .testStreet, table: table,
                                                        budgetBytes: budget, residencyBudget: shared)
        let plan = try XCTUnwrap(OffscreenFramePlan(width: 128, height: 128, maximumBufferBytes: device.maxBufferLength,
                                                    budgetBytes: 1024 * 1024))
        let oldTargets = try StreetOffscreenBindings.allocate(plan: plan, device: device)
        let newTargets = try StreetOffscreenBindings.allocate(plan: plan, device: device)
        let left = try XCTUnwrap(BoxSceneSnapshot.MeshPlacement(translation: [-1.5, 0, 0], resource: changed))
        let right = try XCTUnwrap(BoxSceneSnapshot.MeshPlacement(translation: [1.5, 0, 0], resource: untouched))
        let combined = try XCTUnwrap(BoxSceneSnapshot(eye: [0, 3, 8], target: [0, 1.5, -8],
                                                      boxes: [], meshPlacements: [left, right]))
        let control = try XCTUnwrap(BoxSceneSnapshot(eye: combined.eye, target: combined.target,
                                                     boxes: [], meshPlacements: [right]))
        func pixels(_ targets: StreetOffscreenBindings) -> Data {
            Data(bytes: targets.readback.contents(), count: plan.readbackBytes)
        }
        func read(_ scene: BoxSceneSnapshot) throws -> Data {
            let command = try XCTUnwrap(session.makeCommandBuffer())
            try session.submit(scene, to: newTargets, command: command)
            command.waitUntilCompleted()
            XCTAssertEqual(command.status, .completed)
            return pixels(newTargets)
        }
        let expectedOld = try read(combined)
        let expectedStable = try read(control)

        let gate = try XCTUnwrap(device.makeSharedEvent())
        defer { gate.signaledValue = 1 }
        let old = try XCTUnwrap(session.makeCommandBuffer())
        old.encodeWaitForEvent(gate, value: 1)
        try session.submit(combined, to: oldTargets, command: old)
        typealias Rejection = StreetMeshReplacementSession.Rejection
        XCTAssertThrowsError(try session.replaceMesh(with: .init(handle: changed, mesh: oversized))) {
            XCTAssertEqual($0 as? Rejection, .meshBudgetExceeded)
        }
        XCTAssertThrowsError(try session.replaceMesh(with: .init(handle: .init(rawValue: 3), mesh: blue))) {
            XCTAssertEqual($0 as? Rejection, .unknownHandle)
        }
        XCTAssertEqual(session.logicalBytesInUse(), table.estimatedLogicalBytes)
        try session.replaceMesh(with: .init(handle: changed, mesh: blue))
        XCTAssertEqual(session.logicalBytesInUse(), budget)
        XCTAssertEqual(shared.snapshot.currentLogicalByteCount, budget)
        XCTAssertEqual(shared.snapshot.inFlightRetirement.logicalByteCount, oldCharge)
        XCTAssertEqual(shared.snapshot.resident.logicalByteCount, budget - oldCharge)
        XCTAssertThrowsError(try session.replaceMesh(with: .init(handle: changed, mesh: red))) {
            XCTAssertEqual($0 as? Rejection, .retiredGenerationBusy)
        }
        let next = try XCTUnwrap(session.makeCommandBuffer())
        XCTAssertTrue(next.commandQueue === old.commandQueue)
        try session.submit(combined, to: newTargets, command: next)

        gate.signaledValue = 1
        next.waitUntilCompleted()
        old.waitUntilCompleted()
        XCTAssertEqual(old.status, .completed)
        XCTAssertEqual(shared.snapshot.inFlightRetirement.logicalByteCount, 0)
        XCTAssertEqual(shared.snapshot.currentLogicalByteCount, budget - oldCharge)
        XCTAssertEqual(next.status, .completed)
        XCTAssertEqual(pixels(oldTargets), expectedOld)
        XCTAssertNotEqual(pixels(newTargets), expectedOld)
        XCTAssertEqual(session.logicalBytesInUse(), table.estimatedLogicalBytes)
        XCTAssertEqual(try read(control), expectedStable)
    }

    func testTrackedMeshPosesRejectReusedHandlesAcrossResourceLifetimes() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        typealias Placement = BoxSceneSnapshot.MeshPlacement
        typealias ID = BoxSceneSnapshot.ActorID
        let moving = ID(rawValue: 1), unmoved = ID(rawValue: 2)
        let a = SceneMeshResourceTable.Handle(rawValue: 1), b = SceneMeshResourceTable.Handle(rawValue: 2)
        func entry(_ handle: SceneMeshResourceTable.Handle, color: SIMD3<Float>) throws -> SceneMeshResourceTable.Entry {
            let mesh = try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0, 1, 2], linearColor: color))
            return .init(handle: handle, mesh: mesh)
        }
        let red = try entry(a, color: [1, 0, 0]), blue = try entry(a, color: [0, 0, 1])
        let green = try entry(b, color: [0, 1, 0])
        let table = try XCTUnwrap(SceneMeshResourceTable([red, green]))
        let renderer = try StreetRenderer(device: device, color: ToneMapPass.outputFormat,
                                          meshTable: table.enablingOffscreenReplacement())
        let session = try StreetMeshReplacementSession(renderer: renderer, layout: .testStreet, table: table,
                                                        budgetBytes: 2 * table.estimatedLogicalBytes)
        let plan = try XCTUnwrap(OffscreenFramePlan(width: 128, height: 128,
                                                    maximumBufferBytes: device.maxBufferLength,
                                                    budgetBytes: 1024 * 1024))
        let targets = try StreetOffscreenBindings.allocate(plan: plan, device: device)
        let eye: SIMD3<Float> = [0, 3, 8], target: SIMD3<Float> = [0, 1.5, -8]
        func scene(_ placements: [Placement]) -> BoxSceneSnapshot? {
            BoxSceneSnapshot(eye: eye, target: target, boxes: [], meshPlacements: placements)
        }
        func read(_ placements: [Placement]) throws -> (BoxSceneSnapshot.RegisteredMeshFrame, Data) {
            let snapshot = try XCTUnwrap(scene(placements))
            let command = try XCTUnwrap(session.makeCommandBuffer())
            let frame = try XCTUnwrap(renderer.encodeTrackedMeshes(snapshot: snapshot, aspect: 1,
                                                                    pass: targets.makeScenePass(), command: command))
            try targets.encodeReadback(command)
            try session.trackSubmission(command)
            command.commit()
            command.waitUntilCompleted()
            XCTAssertEqual(command.status, .completed)
            return (frame, Data(bytes: targets.readback.contents(), count: plan.readbackBytes))
        }
        let left = try XCTUnwrap(Placement(translation: [-1.5, 0, 0], resource: a, actorID: moving))
        let rotated = try XCTUnwrap(Placement(translation: [-1, 0, 0], headingRadians: 0.5,
                                              resource: a, actorID: moving))
        let right = try XCTUnwrap(Placement(translation: [1.5, 0, 0], resource: b, actorID: unmoved))
        let scaled = try XCTUnwrap(Placement(translation: left.translation, uniformScale: 2, resource: a, actorID: moving))
        XCTAssertNil(scene([left, rotated]))
        let conflictingBox = try XCTUnwrap(BoxSceneSnapshot.Box(center: .zero, size: [1, 1, 1],
                                                                linearColor: [1, 1, 1], actorID: moving))
        XCTAssertNil(BoxSceneSnapshot(eye: eye, target: target, boxes: [conflictingBox], meshPlacements: [left]))
        let (first, firstPixels) = try read([left, right])
        let (next, nextPixels) = try read([right, rotated])
        let pairs = next.rigidPairs(previous: first)
        XCTAssertEqual(pairs.map(\.actorID), [unmoved, moving])
        XCTAssertEqual(pairs.map(\.previous), [right, left])
        XCTAssertEqual(pairs.map(\.current), [right, rotated])
        XCTAssertNotEqual(firstPixels, nextPixels)
        XCTAssertEqual(next.rigidPairs(previous: nil), [])
        XCTAssertEqual(try read([scaled, right]).0.rigidPairs(previous: first).map(\.actorID), [unmoved])

        try session.replaceMesh(with: blue)
        let (replaced, replacedPixels) = try read([right, rotated])
        XCTAssertEqual(replaced.rigidPairs(previous: next).map(\.actorID), [unmoved])
        XCTAssertNotEqual(replacedPixels, nextPixels)
        try session.evictMesh(a)
        let command = try XCTUnwrap(session.makeCommandBuffer())
        let missing = try XCTUnwrap(scene([left]))
        XCTAssertNil(renderer.encodeTrackedMeshes(snapshot: missing, aspect: 1,
                                                   pass: targets.makeScenePass(), command: command))
        try session.addMesh(blue)
        let (reinstated, reinstatedPixels) = try read([right, rotated])
        XCTAssertEqual(reinstated.rigidPairs(previous: replaced).map(\.actorID), [unmoved])
        XCTAssertEqual(reinstatedPixels, replacedPixels)
    }

    func testOffscreenReplacementChargesTheRetiredTableUntilMetalCompletes() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let mesh = try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0, 1, 2], linearColor: [1, 0, 0]))
        let entries = (1...3).map { SceneMeshResourceTable.Entry(handle: .init(rawValue: $0), mesh: mesh) }
        let first = try XCTUnwrap(SceneMeshResourceTable(Array(entries.prefix(1))))
        let second = try XCTUnwrap(SceneMeshResourceTable(Array(entries.prefix(2))))
        let tooBig = try XCTUnwrap(SceneMeshResourceTable(entries))
        let budget = first.estimatedLogicalBytes + second.estimatedLogicalBytes
        let layout = StreetLayout.testStreet
        typealias Rejection = StreetMeshReplacementSession.Rejection
        XCTAssertThrowsError(try StreetMeshReplacementSession(device: device, layout: layout,
                                                                table: first, budgetBytes: first.estimatedLogicalBytes - 1)) {
            XCTAssertEqual($0 as? Rejection, .meshBudgetExceeded)
        }
        let shared = try meshBudget(budget)
        let session = try StreetMeshReplacementSession(device: device, layout: layout, table: first,
                                                        budgetBytes: budget, residencyBudget: shared)
        let plan = try XCTUnwrap(OffscreenFramePlan(width: 128, height: 128, maximumBufferBytes: device.maxBufferLength,
                                                    budgetBytes: 1024 * 1024))
        let firstTargets = try StreetOffscreenBindings.allocate(plan: plan, device: device)
        let secondTargets = try StreetOffscreenBindings.allocate(plan: plan, device: device)
        let placement = try XCTUnwrap(BoxSceneSnapshot.MeshPlacement(translation: .zero, resource: entries[0].handle))
        let scene = try XCTUnwrap(BoxSceneSnapshot(eye: [0, 3, 8], target: [0, 1.5, -8],
                                                   boxes: [], meshPlacements: [placement]))
        let gate = try XCTUnwrap(device.makeSharedEvent())
        defer { gate.signaledValue = 1 }
        let old = try XCTUnwrap(session.makeCommandBuffer())
        let spare = try XCTUnwrap(session.makeCommandBuffer())
        old.encodeWaitForEvent(gate, value: 1)
        try session.submit(scene, to: firstTargets, command: old)
        XCTAssertThrowsError(try session.submit(scene, to: secondTargets, command: spare)) {
            XCTAssertEqual($0 as? Rejection, .activeGenerationBusy)
        }

        XCTAssertThrowsError(try session.replace(with: tooBig)) {
            XCTAssertEqual($0 as? Rejection, .meshBudgetExceeded)
        }
        XCTAssertEqual(session.logicalBytesInUse(), first.estimatedLogicalBytes)
        try session.replace(with: second)
        XCTAssertEqual(session.logicalBytesInUse(), budget)
        XCTAssertEqual(shared.snapshot.currentLogicalByteCount, budget)
        XCTAssertEqual(shared.snapshot.inFlightRetirement.logicalByteCount, first.estimatedLogicalBytes)
        XCTAssertEqual(shared.snapshot.resident.logicalByteCount, budget - first.estimatedLogicalBytes)
        XCTAssertThrowsError(try session.replace(with: first)) {
            XCTAssertEqual($0 as? Rejection, .retiredGenerationBusy)
        }
        XCTAssertThrowsError(try session.submit(scene, to: secondTargets, command: spare)) {
            XCTAssertEqual($0 as? Rejection, .invalidCommand)
        }
        let new = try XCTUnwrap(session.makeCommandBuffer())
        try session.submit(scene, to: secondTargets, command: new)
        XCTAssertEqual(session.logicalBytesInUse(), budget)

        gate.signaledValue = 1
        old.waitUntilCompleted()
        new.waitUntilCompleted()
        XCTAssertEqual(old.status, .completed)
        XCTAssertEqual(shared.snapshot.inFlightRetirement.logicalByteCount, 0)
        XCTAssertEqual(shared.snapshot.currentLogicalByteCount, budget - first.estimatedLogicalBytes)
        XCTAssertEqual(new.status, .completed)
        XCTAssertEqual(session.logicalBytesInUse(), second.estimatedLogicalBytes)
        let bytes = plan.readbackBytes
        let oldPixels = Data(bytes: firstTargets.readback.contents(), count: bytes)
        let newPixels = Data(bytes: secondTargets.readback.contents(), count: bytes)
        XCTAssertGreaterThan(Set(oldPixels).count, 12)
        XCTAssertEqual(oldPixels, newPixels)
        try session.replace(with: first)
        XCTAssertEqual(session.logicalBytesInUse(), first.estimatedLogicalBytes)
    }

    func testReplacedRendererDoesNotChangeAnInFlightMeshOnMetal() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let gate = try XCTUnwrap(device.makeSharedEvent())
        defer { gate.signaledValue = 1 }
        let plan = try XCTUnwrap(OffscreenFramePlan(width: 128, height: 128, maximumBufferBytes: device.maxBufferLength,
                                                    budgetBytes: 1024 * 1024))
        let oldTargets = try StreetOffscreenBindings.allocate(plan: plan, device: device)
        let newTargets = try StreetOffscreenBindings.allocate(plan: plan, device: device)
        let handle = SceneMeshResourceTable.Handle(rawValue: 1)
        let placement = try XCTUnwrap(BoxSceneSnapshot.MeshPlacement(translation: .zero, resource: handle))
        let scene = try XCTUnwrap(BoxSceneSnapshot(eye: [0, 3, 8], target: [0, 1.5, -8],
                                                   boxes: [], meshPlacements: [placement]))

        func makeRenderer(_ color: SIMD3<Float>) throws -> StreetRenderer {
            let mesh = try XCTUnwrap(SceneMesh(vertices: vertices, indices: [0, 1, 2], linearColor: color))
            let table = try XCTUnwrap(SceneMeshResourceTable([.init(handle: handle, mesh: mesh)]))
            return try StreetRenderer(device: device, color: ToneMapPass.outputFormat,
                                      layout: StreetLayout.testStreet, meshTable: table)
        }

        func submit(_ renderer: StreetRenderer, to targets: StreetOffscreenBindings,
                    waitForGate: Bool) throws -> any MTLCommandBuffer {
            let command = try XCTUnwrap(renderer.queue.makeCommandBuffer())
            XCTAssertTrue(command.retainedReferences)
            if waitForGate { command.encodeWaitForEvent(gate, value: 1) }
            XCTAssertTrue(renderer.encode(snapshot: scene, aspect: 1, pass: targets.makeScenePass(), command: command))
            try targets.encodeReadback(command)
            command.commit()
            return command
        }

        weak var oldRenderer: StreetRenderer?
        let old = try autoreleasepool {
            let renderer = try makeRenderer([1, 0, 0])
            oldRenderer = renderer
            return try submit(renderer, to: oldTargets, waitForGate: true)
        }
        XCTAssertNil(oldRenderer)
        let replacement = try makeRenderer([0, 0, 1])
        let new = try submit(replacement, to: newTargets, waitForGate: false)
        XCTAssertNotEqual(old.status, .completed)
        gate.signaledValue = 1
        old.waitUntilCompleted()
        new.waitUntilCompleted()
        XCTAssertEqual(old.status, .completed)
        XCTAssertEqual(new.status, .completed)

        func colorCounts(_ targets: StreetOffscreenBindings) -> (red: Int, blue: Int) {
            let pixels = targets.readback.contents().assumingMemoryBound(to: UInt8.self)
            var redCount = 0
            var blueCount = 0
            // Inspect the projected triangle's center, excluding most of the background.
            for y in 40..<84 {
                for x in 46..<82 {
                    let index = 4 * (y * plan.width + x)
                    let blue = Int(pixels[index]), green = Int(pixels[index + 1]), red = Int(pixels[index + 2])
                    if red > blue + 80, red > green + 80 { redCount += 1 }
                    if blue > red + 80, blue > green + 80 { blueCount += 1 }
                }
            }
            return (redCount, blueCount)
        }
        let firstColors = colorCounts(oldTargets)
        let nextColors = colorCounts(newTargets)
        XCTAssertGreaterThan(firstColors.red, 40)
        XCTAssertGreaterThan(nextColors.blue, 40)
        XCTAssertEqual(firstColors.blue, 0)
        XCTAssertEqual(nextColors.red, 0)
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
