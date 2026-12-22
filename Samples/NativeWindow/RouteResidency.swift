import AegisAssets
import AegisCore
import AegisPlatform
import Foundation
import os

/// One ledger per session. Only the prefetch is optional.
final class RouteResidency {
    static let limit = 64 * 1024 * 1024
    let ledger = ResourceResidencyBudget(limits: ResourceResidencyBudgetLimits(
        maximumDecodePeakEstimatedBytes: limit, maximumStagingEstimatedBytes: limit,
        maximumResidentEstimatedBytes: limit, maximumInFlightRetirementEstimatedBytes: limit,
        maximumTotalEstimatedBytes: limit, maximumTotalLogicalBytes: limit, maximumLiveLeaseCount: 24)!)

    typealias Asset = StaticMeshPack.ResidentMesh

    private(set) var required: Asset?
    private var trims = 0
    private var hits = 0
    private var misses = 0
    private var retryTick = 0
    private var failedPrefetches = 0
    private var samples = 0
    private var missingSystemSamples = 0
    private var elevatedSystemSamples = 0
    private weak var lastTrimmed: Asset?
    private var prefetch: (index: Int, asset: Asset)?
    private var monitor: NativeResourcePressureMonitor?
    private var replay: ResourcePressurePolicy?
    private static let decodePeak = 4 << 20
    private static let resident = 4096

    private static func url(_ index: Int) throws -> URL {
        guard (0...2).contains(index),
              let url = try demoResources.require().url(forResource: "sector-\(index)", withExtension: "mesh.json",
                                          subdirectory: "SectorFixtures") else { throw Failure.missing }
        return url
    }

    static func decode(_ index: Int, ledger: ResourceResidencyBudget) throws -> Asset {
        try StaticMeshPack.readResident(from: url(index), budget: ledger,
                                       estimatedDecodePeakBytes: decodePeak, estimatedResidentBytes: resident)
    }

    enum Failure: Error { case missing, leak }

    @MainActor
    func load(runtime: EngineRuntime, observeSystem: Bool) async throws {
        guard let thresholds = ResourcePressurePolicy.ByteThresholds(
            lowWaterBytes: 40 << 20, warningBytes: 48 << 20, criticalBytes: 56 << 20),
              let config = ResourcePressurePolicy.Configuration(budgetLimits: ledger.limits,
                engineEstimateThresholds: thresholds, maximumOptionalAdmissionEstimatedBytes: UInt64(Self.decodePeak),
                maximumResidencyReductionEstimatedBytes: UInt64(Self.resident),
                minimumRecoverySamples: 2, recoveryCooldownNanoseconds: 50_000_000)
        else { throw Failure.missing }
        if observeSystem {
            guard let source = NativeResourcePressureMonitor(budget: ledger, configuration: config)
            else { throw Failure.missing }
            monitor = source
        } else {
            replay = ResourcePressurePolicy(configuration: config)
        }
        let gate = OSAllocatedUnfairLock(initialState: false)
        defer { gate.withLock { $0 = true } }
        let active = try runtime.submitJob(estimatedMemoryBytes: 4096) {
            let deadline = ContinuousClock.now + .seconds(3)
            while !gate.withLock({ $0 }) && ContinuousClock.now < deadline {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
        let requiredJob = try runtime.submitJob(estimatedMemoryBytes: Self.decodePeak) { [ledger] in
            try Self.decode(0, ledger: ledger)
        }
        // Exercise cancellation without opening an asset before the policy grants it.
        let optionalJob = try runtime.submitJob(estimatedMemoryBytes: Self.decodePeak) {
            try Task.checkCancellation()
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
        try await updatePrefetch(runtime, tick: 0, next: 1)
        guard let m = runtime.jobMetrics, m.rejectedCount == 1, m.cancelledCount == 1,
              m.peakQueueDepth == 2 else { throw Failure.leak }
    }

    @MainActor
    func updatePrefetch(_ runtime: EngineRuntime, tick: Int, next: Int) async throws {
        try Task.checkCancellation()
        let decision: ResourcePressurePolicy.Decision
        let scripted = replay != nil
        if scripted {
            let pressure: ResourcePressurePolicy.SystemPressure? = switch tick {
            case 4: .warning
            case 5: nil
            case 23...25: .critical
            default: .normal
            }
            guard let sample = replay?.evaluate(.init(residency: ledger.snapshot, systemPressure: pressure,
                monotonicTimeNanoseconds: UInt64(tick) * 1_000_000_000 / 60)) else { throw Failure.missing }
            decision = sample
        } else {
            guard let sample = monitor?.sample() else { throw Failure.missing }
            decision = sample
        }
        samples += 1
        if decision.missingSignals.contains(.systemPressure) { missingSystemSamples += 1 }
        if decision.activeSignals.contains(.systemPressure) { elevatedSystemSamples += 1 }
        if case let .request(limit) = decision.residencyReduction, limit >= UInt64(Self.resident),
           prefetch != nil {
            if scripted, lastTrimmed != nil { throw Failure.leak }
            lastTrimmed = prefetch?.asset
            prefetch = nil
            trims += 1
        } else if prefetch == nil, tick >= retryTick, case let .allow(limit) = decision.optionalAdmission,
                  limit >= UInt64(Self.decodePeak) {
            do {
                let job = try runtime.submitJob(estimatedMemoryBytes: Self.decodePeak) { [ledger] in
                    try Task.checkCancellation()
                    // A bad optional refresh must leave the playable sector intact.
                    if scripted && tick == 9 { _ = try StaticMeshPack.decode(Data("{".utf8)) }
                    let now = scripted ? decision.sampledAtMonotonicNanoseconds : DispatchTime.now().uptimeNanoseconds
                    return try StaticMeshPack.readOptionalResident(from: Self.url(next), budget: ledger,
                        estimatedDecodePeakBytes: Self.decodePeak, estimatedResidentBytes: Self.resident,
                        pressure: decision, atMonotonicTimeNanoseconds: now, maximumSampleAgeNanoseconds: 50_000_000)
                }
                let asset = try await withTaskCancellationHandler {
                    try await job.value()
                } onCancel: { job.cancel() }
                try Task.checkCancellation()
                if let asset { prefetch = (next, asset) }
            } catch EngineJobSystemError.queueFull, EngineJobSystemError.memoryBudgetFull,
                    is ResourceResidencyBudgetError {
                // Another owner consumed the grant. The required load remains independent.
                retryTick = tick + 2
            } catch Failure.missing, is StaticMeshPackError, is POSIXError,
                    StaticMeshPackDecodeBudgetError.invalidEstimate {
                failedPrefetches += 1
                retryTick = tick + 2
            }
        }
        if scripted {
            let deferred = (4...6).contains(tick) || (9...10).contains(tick) || (23...26).contains(tick)
            guard deferred ? prefetch == nil : prefetch?.index == next else { throw Failure.leak }
        }
    }

    @MainActor
    func candidate(_ index: Int, corrupt: Bool, runtime: EngineRuntime) async throws -> Asset {
        // A failed reimport must reach the parser even on a cache hit.
        if !corrupt, let prefetch, prefetch.index == index {
            hits += 1
            return prefetch.asset
        }
        let job = try runtime.submitJob(estimatedMemoryBytes: Self.decodePeak) { [ledger] in
            if corrupt { _ = try StaticMeshPack.decode(Data("{".utf8)) }
            return try Self.decode(index, ledger: ledger)
        }
        let asset = try await job.value()
        misses += 1
        return asset
    }

    func commit(_ asset: Asset) {
        required = asset
        prefetch = nil
    }

    func verifyPressure() throws {
        guard samples == 33 else { throw Failure.missing }
        if replay != nil {
            guard trims == 2, hits == 1, misses == 1, failedPrefetches == 1, lastTrimmed == nil,
                  missingSystemSamples == 1, elevatedSystemSamples == 4
            else { throw Failure.leak }
        } else {
            print("macOS pressure samples", samples, "unknown", missingSystemSamples,
                  "elevated", elevatedSystemSamples)
        }
        print("Sector pressure", replay == nil ? "native" : "scripted",
              "trims", trims, "cache hits", hits, "required decodes", misses, "prefetch failures", failedPrefetches)
    }
}
