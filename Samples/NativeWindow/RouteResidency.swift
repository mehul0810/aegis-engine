import AegisAssets
import AegisCore
import Foundation
import os

/// One ledger per session. Only the prefetch is optional.
final class RouteResidency {
    static let limit = 64 * 1024 * 1024
    let ledger = ResourceResidencyBudget(limits: ResourceResidencyBudgetLimits(
        maximumDecodePeakEstimatedBytes: limit, maximumStagingEstimatedBytes: limit,
        maximumResidentEstimatedBytes: limit, maximumInFlightRetirementEstimatedBytes: limit,
        maximumTotalEstimatedBytes: limit, maximumTotalLogicalBytes: limit, maximumLiveLeaseCount: 24)!)

    struct Asset: Sendable {
        let mesh: SceneMesh
        let lease: ResourceResidencyLease
    }

    var required: Asset?
    var prefetch: Asset?

    static func decode(_ index: Int, ledger: ResourceResidencyBudget) throws -> Asset {
        guard (0...2).contains(index),
              let url = Bundle.module.url(forResource: "sector-\(index)", withExtension: "mesh.json",
                                          subdirectory: "SectorFixtures") else { throw Failure.missing }
        let mesh = try StaticMeshPack.read(from: url, decodeBudget: ledger, estimatedDecodePeakBytes: 4 << 20)
        let bytes = mesh.logicalByteCount
        guard bytes <= 4096, let size = ResourceResidencyEstimate(logicalByteCount: bytes, estimatedByteCount: 4096)
        else { throw Failure.missing }
        return Asset(mesh: mesh, lease: try ledger.admit(size, to: .resident))
    }

    enum Failure: Error { case missing, leak }

    @MainActor
    func load(runtime: EngineRuntime) async throws {
        let gate = OSAllocatedUnfairLock(initialState: false)
        defer { gate.withLock { $0 = true } }
        let active = try runtime.submitJob(estimatedMemoryBytes: 4096) {
            let deadline = ContinuousClock.now + .seconds(3)
            while !gate.withLock({ $0 }) && ContinuousClock.now < deadline {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
        let requiredJob = try runtime.submitJob(estimatedMemoryBytes: 4 << 20) { [ledger] in
            try Self.decode(0, ledger: ledger)
        }
        let optionalJob = try runtime.submitJob(estimatedMemoryBytes: 4 << 20) { [ledger] in
            try Self.decode(1, ledger: ledger)
        }
        do {
            _ = try runtime.submitJob(estimatedMemoryBytes: 4096) { 0 }
            throw Failure.leak
        } catch EngineJobSystemError.queueFull(limit: 2) { }
        optionalJob.cancel()
        gate.withLock { $0 = true }
        try await active.value()
        do {
            _ = try await optionalJob.value()
            throw Failure.leak
        } catch is CancellationError { }
        required = try await requiredJob.value()
        prefetch = try await loadOptional(runtime)
        guard let m = runtime.jobMetrics, m.rejectedCount == 1, m.cancelledCount == 1,
              m.peakQueueDepth == 2 else { throw Failure.leak }
    }

    @MainActor
    private func loadOptional(_ runtime: EngineRuntime) async throws -> Asset {
        let job = try runtime.submitJob(estimatedMemoryBytes: 4 << 20) { [ledger] in
            try Self.decode(1, ledger: ledger)
        }
        return try await job.value()
    }

    @MainActor
    func checkPressure(_ runtime: EngineRuntime) async throws {
        let before = ledger.snapshot
        let identity = required?.lease
        prefetch = nil
        guard ledger.snapshot.currentEstimatedByteCount == before.currentEstimatedByteCount - 4096,
              required?.lease === identity, required != nil else { throw Failure.leak }
        prefetch = try await loadOptional(runtime)
        guard ledger.snapshot.currentEstimatedByteCount == before.currentEstimatedByteCount else { throw Failure.leak }
    }
}
