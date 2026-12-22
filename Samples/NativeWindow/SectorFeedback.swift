import AegisCore
import AegisMetal
import Foundation

/// Keep optional admission and diagnostics separate from the mandatory v2 report.
struct SectorFeedback {
    enum Mode: String {
        case shadow = "--feedback"
        case prefetch = "--prefetch"
        case asynchronous = "--async-prefetch"
    }

    typealias Coordinator = OptionalWorkOrchestrator.Coordinator
    private var latest: Coordinator.Decision?

    mutating func takeDecision() -> Coordinator.Decision? {
        defer { latest = nil }
        return latest
    }

    private var coordinator: Coordinator
    private var memory: ResourcePressurePolicy
    private let budgets: Coordinator.TimingBudgets
    private let tileBytes: UInt64
    private var start: UInt64?
    private var settlement: UInt64 = 0
    private var peakUpdate: UInt64 = 0

    init(ledger: ResourceResidencyBudget, tileBytes: UInt64) throws {
        let total = UInt64(ledger.limits.maximumTotalEstimatedBytes)
        guard let thresholds = ResourcePressurePolicy.ByteThresholds(
                  lowWaterBytes: total / 2, warningBytes: total - total / 4, criticalBytes: total),
              let configuration = ResourcePressurePolicy.Configuration(budgetLimits: ledger.limits,
                  engineEstimateThresholds: thresholds, maximumOptionalAdmissionEstimatedBytes: tileBytes,
                  maximumResidencyReductionEstimatedBytes: 0, minimumRecoverySamples: 2,
                  recoveryCooldownNanoseconds: 0, observesSystemPressure: false),
              let policy = OptionalWorkOrchestrator(maximumPhysicsBodies: 1, maximumPhysicsChanges: 1,
                  cpuWarningRatio: 0.8, cpuCriticalRatio: 1),
              let budgets = Coordinator.TimingBudgets(cpu: 4_000_000, gpu: 8_000_000, storage: 20_000_000)
        else { throw RenderError.resources }
        self.tileBytes = tileBytes
        self.budgets = budgets
        memory = .init(configuration: configuration)
        coordinator = .init(policy: policy)
    }

    mutating func begin(settlingSince start: UInt64, elapsed: UInt64) {
        self.start = start
        settlement = elapsed
        peakUpdate = 0
    }

    mutating func recordUpdate(_ elapsed: UInt64) {
        guard start != nil else { return }
        peakUpdate = max(peakUpdate, elapsed)
    }

    mutating func complete(step: UInt64?, gpuMS: Double, residency: ResourceResidencyBudgetSnapshot) throws {
        guard let start else { throw RenderError.resources }
        self.start = nil
        let thermal = ProcessInfo.processInfo.thermalState
        let limited: Bool?
        switch thermal {
        case .nominal, .fair: limited = false
        case .serious, .critical: limited = true
        @unknown default: limited = nil
        }
        let now = DispatchTime.now().uptimeNanoseconds
        let pressure = memory.evaluate(.init(residency: residency, systemPressure: nil, monotonicTimeNanoseconds: now))
        let gpu = UInt64(exactly: (gpuMS * 1_000_000).rounded())
        guard let decision = coordinator.evaluateMeasured(pressure: pressure, budgets: budgets,
            cpuNanoseconds: peakUpdate, gpuNanoseconds: gpu, storageNanoseconds: settlement,
            thermalLimited: limited, startedAt: start, now: now, maximumAge: 250_000_000,
            activePhysics: 0, physicsBytes: 0, streamingBytes: tileBytes, currentRank: 0,
            minimumRank: 0, preferredRank: 0, overlapBytes: tileBytes, transitionCooldown: 0)
        else { throw RenderError.resources }
        latest = decision
        guard let step else { return }
        let row: [String: Any] = [
            "routeFrameId": "route-\(step)", "windowNS": now - start, "peakUpdateNS": peakUpdate,
            "settlementNS": settlement, "gpuNS": gpu ?? 0, "thermalRaw": thermal.rawValue,
            "bottleneck": String(describing: decision.bottleneck),
            "optionalTileBytes": decision.plan.streamingAdmissionBytes,
            "workerHeadroom": decision.allowsPhysicsWorkers(atMonotonicTimeNanoseconds: now)
        ]
        try Self.write(row)
    }

    static func write(_ row: [String: Any]) throws {
        var line = try JSONSerialization.data(withJSONObject: row, options: .sortedKeys)
        line.append(10)
        try FileHandle.standardError.write(contentsOf: line)
    }
}
