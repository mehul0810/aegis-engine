import AegisCore
import AegisMetal
import Foundation
import Metal

/// This fixture creates actual device allocations against deliberately tight
/// sample thresholds. It never requests or infers OS memory pressure.
@MainActor
struct RouteQuality {
    private var policy: ResourcePressurePolicy
    private let baseline: UInt64

    init(device: any MTLDevice, ledger: ResourceResidencyBudget) throws {
        baseline = UInt64(device.currentAllocatedSize)
        guard let engine = ResourcePressurePolicy.ByteThresholds(lowWaterBytes: 48 << 20,
            warningBytes: 56 << 20, criticalBytes: 64 << 20),
              let metal = ResourcePressurePolicy.ByteThresholds(lowWaterBytes: baseline + (4 << 20),
                warningBytes: baseline + (8 << 20), criticalBytes: baseline + (24 << 20)),
              let config = ResourcePressurePolicy.Configuration(budgetLimits: ledger.limits,
                engineEstimateThresholds: engine, maximumOptionalAdmissionEstimatedBytes: 0,
                maximumResidencyReductionEstimatedBytes: 0, minimumRecoverySamples: 2,
                recoveryCooldownNanoseconds: 0, metalAllocationThresholds: metal,
                observesSystemPressure: false) else { throw RenderError.resources }
        policy = ResourcePressurePolicy(configuration: config)
    }

    mutating func extent(device: any MTLDevice, ledger: ResourceResidencyBudget, load: Bool) throws -> Int {
        let bytes = 16 << 20
        let estimate = ResourceResidencyEstimate(logicalByteCount: bytes, estimatedByteCount: bytes)!
        let lease = load ? try ledger.admit(estimate, to: .resident) : nil
        let allocation = load ? device.makeBuffer(length: bytes, options: .storageModePrivate) : nil
        guard !load || allocation?.storageMode == .private else { throw RenderError.resources }
        defer { withExtendedLifetime((lease, allocation)) {} }
        let measured = UInt64(device.currentAllocatedSize)
        ledger.record(.init(source: .metalDeviceAllocation, byteCount: measured))
        let decision = policy.evaluate(.init(residency: ledger.snapshot, systemPressure: nil,
            monotonicTimeNanoseconds: DispatchTime.now().uptimeNanoseconds))
        print("Route budget", baseline, measured, decision.status, decision.priority)
        guard decision.status != .telemetryUnavailable,
              !load || decision.activeSignals.contains(.metalAllocation) else { throw RenderError.resources }
        return decision.priority == .normal ? 640 : 512
    }
}
