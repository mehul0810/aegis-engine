import AegisCore
import AegisMetal
import Foundation
import Metal
import os

/// Mutable mesh resources for the opt-in native scene. Draws and updates share the
/// main actor and the renderer's command queue.
@MainActor
package final class NativeStreetMeshStream {
    /// Latest completed scene update and GPU command. No drawable or scene ownership.
    package final class FrameCosts: Sendable {
        package struct Sample: Sendable {
            package let startedAt: UInt64
            package let updateNS: UInt64
            package let gpuMS: Double
        }

        private let latest = OSAllocatedUnfairLock(initialState: (stamp: UInt64(0), sample: Sample?.none))

        package init() {}

        package func take() -> Sample? {
            latest.withLock { state in
                defer { state.sample = nil }
                return state.sample
            }
        }

        func record(_ sample: Sample) {
            latest.withLock { state in
                guard sample.startedAt > state.stamp else { return }
                state = (sample.startedAt, sample)
            }
        }
    }

    private var updateTiming: (start: UInt64, elapsed: UInt64)?

    package enum ManualPreviewResult: Equatable {
        case disabled
        case waitingForRetirement
        case unchanged
        case adopted(handle: SceneMeshResourceTable.Handle, logicalBytes: Int, maximumLogicalBytes: Int,
                     stageAndUploadMilliseconds: Double)
        case rejected(String)
    }

    package enum ChangeResult: Equatable {
        case unchanged, added, evicted, stillReferenced, uploadFailed
        case rejected(StreetMeshReplacementSession.Rejection)
    }

    private let residency: StreetMeshReplacementSession
    private let streaming: NativeStreetScene.MeshStreaming?
    private let manualPreview: NativeStreetScene.ManualMeshPreview?
    private var currentTable: SceneMeshResourceTable
    package private(set) var lastChange: ChangeResult = .unchanged

    package init(renderer: StreetRenderer, layout: StreetLayout, table: SceneMeshResourceTable,
                 streaming: NativeStreetScene.MeshStreaming?,
                 manualPreview: NativeStreetScene.ManualMeshPreview? = nil) throws {
        // A preview owns a fixed table. A stream may evict and reuse the
        // same handle with different content, invalidating that baseline.
        guard manualPreview == nil || streaming == nil else {
            throw RenderError.badCommand("Manual preview requires a fixed mesh table")
        }
        self.streaming = streaming
        self.manualPreview = manualPreview
        currentTable = table
        let budgetBytes = streaming?.budgetBytes ?? manualPreview?.maximumLogicalMeshBytesInUse
            ?? table.estimatedLogicalBytes
        residency = try StreetMeshReplacementSession(renderer: renderer, layout: layout, table: table,
                                                       budgetBytes: budgetBytes, residencyBudget: streaming?.residencyBudget)
    }

    package func advance(_ scene: NativeStreetSceneSession, input: NativeStreetSceneInput) -> NativeStreetSceneSession.AdvanceResult {
        let start = streaming?.frameCosts == nil ? nil : DispatchTime.now().uptimeNanoseconds
        defer {
            if let start { updateTiming = (start, DispatchTime.now().uptimeNanoseconds - start) }
        }
        let change: NativeStreetScene.MeshStreaming.Change?
        if let streaming {
            // A game callback may synchronously publish another generation.
            // Never apply a proposal computed for the earlier visible table.
            let revision = residency.meshRevision
            change = streaming.nextChange(residency.installedHandles, scene.snapshot)
            lastChange = residency.matches(revision)
                ? apply(change, holding: scene.snapshot) : .rejected(.staleRevision)
        } else {
            change = nil
            lastChange = .unchanged
        }
        let failed: Bool
        switch lastChange {
        case .unchanged, .added, .evicted: failed = false
        case .stillReferenced, .uploadFailed, .rejected:
            // Preserve optional backpressure for diagnostics. The proposed scene
            // still has to validate every placement against installed handles.
            if case .optionalDetails = change { failed = false }
            else { failed = true }
        }
        return scene.advance(input, installedMeshes: residency.installedHandles, admissionFailed: failed)
    }

    package var installedHandles: Set<SceneMeshResourceTable.Handle> { residency.installedHandles }

    package func logicalMeshBytesInUse() -> Int { residency.logicalBytesInUse() }

    func canSubmit() -> Bool { residency.canSubmit() }

    package func previewStagedMeshes() -> ManualPreviewResult {
        guard let manualPreview else { return .disabled }
        guard residency.canReplaceMesh() else { return .waitingForRetirement }
        let stageStart = ProcessInfo.processInfo.systemUptime

        let revision = residency.meshRevision
        let staged: SceneMeshResourceTable
        do {
            staged = try manualPreview.stage()
        } catch {
            return .rejected("Staging failed: \(error)")
        }

        guard residency.matches(revision) else {
            return .rejected("Registered mesh content changed during staging")
        }
        guard staged.entries.count == currentTable.entries.count,
              staged.logicalByteBudget == currentTable.logicalByteBudget,
              staged.shareIdenticalTextures == currentTable.shareIdenticalTextures,
              staged.shareMaterialPipelines == currentTable.shareMaterialPipelines,
              staged.measureUploadTiming == currentTable.measureUploadTiming,
              staged.estimatedLogicalBytes <= SceneMeshResourceTable.maximumLogicalBytes else {
            return .rejected("The staged table changed its renderer policy, entry count, or table budget")
        }

        let previous = Dictionary(uniqueKeysWithValues: currentTable.entries.map { ($0.handle, $0.mesh) })
        let candidates = Dictionary(uniqueKeysWithValues: staged.entries.map { ($0.handle, $0.mesh) })
        guard Set(previous.keys) == Set(candidates.keys), Set(previous.keys) == residency.installedHandles else {
            return .rejected("The staged table changed registered mesh IDs")
        }

        let changed = staged.entries.filter { previous[$0.handle] != $0.mesh }
        guard changed.count <= 1 else {
            return .rejected("A manual preview may change only one registered mesh per frame-boundary swap")
        }
        guard let replacement = changed.first else { return .unchanged }

        let activeBytes = residency.logicalBytesInUse()
        let replacementBytes = SceneMeshResourceTable.logicalBytes(for: replacement.mesh)
        guard activeBytes <= manualPreview.maximumLogicalMeshBytesInUse,
              replacementBytes <= manualPreview.maximumLogicalMeshBytesInUse - activeBytes else {
            return .rejected("The old table and staged mesh exceed the configured logical overlap budget")
        }

        do {
            try residency.replaceMesh(with: replacement, expecting: revision)
        } catch let rejection as StreetMeshReplacementSession.Rejection {
            return .rejected("Renderer rejected the staged mesh: \(rejection)")
        } catch {
            return .rejected("Renderer upload failed: \(error)")
        }
        currentTable = staged
        return .adopted(handle: replacement.handle, logicalBytes: residency.logicalBytesInUse(),
                        maximumLogicalBytes: manualPreview.maximumLogicalMeshBytesInUse,
                        stageAndUploadMilliseconds: max(0, (ProcessInfo.processInfo.systemUptime - stageStart) * 1_000))
    }

    package func trackSubmission(_ command: any MTLCommandBuffer,
                                 retaining sector: NativeStreetScene.SectorBinding? = nil,
                                 encodedScene: Bool = true) throws {
        let timing = updateTiming
        updateTiming = nil
        try residency.trackSubmission(command)
        if encodedScene, let timing, let costs = streaming?.frameCosts {
            command.addCompletedHandler { completed in
                let gpuMS = completed.status == .completed
                    ? (completed.gpuEndTime - completed.gpuStartTime) * 1000 : 0
                costs.record(.init(startedAt: timing.start, updateNS: timing.elapsed, gpuMS: gpuMS))
            }
        }
        if let sector {
            command.addCompletedHandler { _ in withExtendedLifetime(sector.owner) {} }
        }
    }

    private func apply(_ change: NativeStreetScene.MeshStreaming.Change?,
                       holding snapshot: BoxSceneSnapshot) -> ChangeResult {
        do {
            switch change {
            case let .add(entry):
                try residency.addMesh(entry)
                return .added
            case let .optionalDetails(details, pressure):
                switch try residency.adjustOptionalMeshes(details, protecting: snapshot, pressure: pressure) {
                case .evicted: return .evicted
                case .restored: return .added
                case .unchanged: return .unchanged
                }
            case let .evict(handle):
                if snapshot.meshPlacements?.contains(where: { $0.resource == handle }) == true {
                    return .stillReferenced
                }
                try residency.evictMesh(handle)
                return .evicted
            case nil:
                return .unchanged
            }
        } catch let rejection as StreetMeshReplacementSession.Rejection {
            return .rejected(rejection)
        } catch {
            return .uploadFailed
        }
    }
}
