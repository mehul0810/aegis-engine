import Foundation

/// The allocation phase charged to a resource residency budget.
public enum ResourceResidencyPhase: Hashable, Sendable {
    /// Temporary peak working set while decoding an input into its runtime representation.
    case decodePeak
    /// CPU-side data retained while it is prepared for or transferred to a device.
    case staging
    /// Resources available to active users.
    case resident
    /// Resources no longer admitted for new work, but retained until in-flight users finish.
    case inFlightRetirement
}

/// A logical payload size and a conservative allocation estimate for one residency phase.
/// These values are caller-provided accounting inputs; neither is a process or device measurement.
public struct ResourceResidencyEstimate: Equatable, Sendable {
    /// Bytes in the logical payload represented by this charge.
    public let logicalByteCount: Int
    /// Estimated bytes charged against the selected phase and aggregate estimate limits.
    public let estimatedByteCount: Int

    public init?(logicalByteCount: Int, estimatedByteCount: Int) {
        guard logicalByteCount >= 0, estimatedByteCount >= 0,
              logicalByteCount > 0 || estimatedByteCount > 0 else { return nil }
        self.logicalByteCount = logicalByteCount
        self.estimatedByteCount = estimatedByteCount
    }
}

/// A measured, aggregate system reading. Process footprint and Metal device allocation are
/// intentionally kept out of the per-resource estimate ledger; on unified memory they may overlap.
public struct ResourceResidencyMeasurement: Equatable, Sendable {
    public enum Source: Hashable, Sendable {
        case processPhysicalFootprint
        case metalDeviceAllocation
    }

    public let source: Source
    public let byteCount: UInt64

    public init(source: Source, byteCount: UInt64) {
        self.source = source
        self.byteCount = byteCount
    }
}

public enum ResourceResidencyBudgetError: Error, Equatable, Sendable {
    case phaseBudgetExceeded(phase: ResourceResidencyPhase, requiredEstimatedByteCount: Int, limit: Int)
    case totalEstimatedBudgetExceeded(requiredEstimatedByteCount: Int, limit: Int)
    case logicalBudgetExceeded(requiredLogicalByteCount: Int, limit: Int)
    case leaseCountBudgetExceeded(limit: Int)
    case counterOverflow
    case invalidAdmissionBatch
}

/// Independent per-phase and aggregate limits for caller-estimated resource use.
/// The limits do not claim to cap transient driver allocations or total OS-reported memory.
public struct ResourceResidencyBudgetLimits: Equatable, Sendable {
    /// Hard cap for lease records so zero-byte or tiny estimates cannot grow bookkeeping without bound.
    public static let maximumSupportedLiveLeaseCount = 1_048_576

    public let maximumDecodePeakEstimatedBytes: Int
    public let maximumStagingEstimatedBytes: Int
    public let maximumResidentEstimatedBytes: Int
    public let maximumInFlightRetirementEstimatedBytes: Int
    public let maximumTotalEstimatedBytes: Int
    public let maximumTotalLogicalBytes: Int
    public let maximumLiveLeaseCount: Int

    public init?(maximumDecodePeakEstimatedBytes: Int,
                 maximumStagingEstimatedBytes: Int,
                 maximumResidentEstimatedBytes: Int,
                 maximumInFlightRetirementEstimatedBytes: Int,
                 maximumTotalEstimatedBytes: Int,
                 maximumTotalLogicalBytes: Int,
                 maximumLiveLeaseCount: Int) {
        let limits = [maximumDecodePeakEstimatedBytes, maximumStagingEstimatedBytes,
                      maximumResidentEstimatedBytes, maximumInFlightRetirementEstimatedBytes,
                      maximumTotalEstimatedBytes, maximumTotalLogicalBytes]
        guard limits.allSatisfy({ $0 >= 0 }),
              (0...Self.maximumSupportedLiveLeaseCount).contains(maximumLiveLeaseCount) else { return nil }
        self.maximumDecodePeakEstimatedBytes = maximumDecodePeakEstimatedBytes
        self.maximumStagingEstimatedBytes = maximumStagingEstimatedBytes
        self.maximumResidentEstimatedBytes = maximumResidentEstimatedBytes
        self.maximumInFlightRetirementEstimatedBytes = maximumInFlightRetirementEstimatedBytes
        self.maximumTotalEstimatedBytes = maximumTotalEstimatedBytes
        self.maximumTotalLogicalBytes = maximumTotalLogicalBytes
        self.maximumLiveLeaseCount = maximumLiveLeaseCount
    }

    fileprivate func estimatedLimit(for phase: ResourceResidencyPhase) -> Int {
        switch phase {
        case .decodePeak: maximumDecodePeakEstimatedBytes
        case .staging: maximumStagingEstimatedBytes
        case .resident: maximumResidentEstimatedBytes
        case .inFlightRetirement: maximumInFlightRetirementEstimatedBytes
        }
    }
}

public struct ResourceResidencyPhaseUsage: Equatable, Sendable {
    public let logicalByteCount: Int
    public let estimatedByteCount: Int
    public let peakLogicalByteCount: Int
    public let peakEstimatedByteCount: Int
}

/// Current and high-water accounting values. Measured system counters are separate from estimates.
public struct ResourceResidencyBudgetSnapshot: Equatable, Sendable {
    public let decodePeak: ResourceResidencyPhaseUsage
    public let staging: ResourceResidencyPhaseUsage
    public let resident: ResourceResidencyPhaseUsage
    public let inFlightRetirement: ResourceResidencyPhaseUsage
    public let currentLogicalByteCount: Int
    public let peakLogicalByteCount: Int
    public let currentEstimatedByteCount: Int
    public let peakEstimatedByteCount: Int
    public let liveLeaseCount: Int
    public let peakLiveLeaseCount: Int
    public let processPhysicalFootprintBytes: UInt64?
    public let peakProcessPhysicalFootprintBytes: UInt64?
    public let metalDeviceAllocationBytes: UInt64?
    public let peakMetalDeviceAllocationBytes: UInt64?

    fileprivate init(phases: [ResourceResidencyPhase: ResourceResidencyPhaseUsage],
                     currentLogicalByteCount: Int, peakLogicalByteCount: Int,
                     currentEstimatedByteCount: Int, peakEstimatedByteCount: Int,
                     liveLeaseCount: Int, peakLiveLeaseCount: Int,
                     processPhysicalFootprintBytes: UInt64?, peakProcessPhysicalFootprintBytes: UInt64?,
                     metalDeviceAllocationBytes: UInt64?, peakMetalDeviceAllocationBytes: UInt64?) {
        decodePeak = phases[.decodePeak]!
        staging = phases[.staging]!
        resident = phases[.resident]!
        inFlightRetirement = phases[.inFlightRetirement]!
        self.currentLogicalByteCount = currentLogicalByteCount
        self.peakLogicalByteCount = peakLogicalByteCount
        self.currentEstimatedByteCount = currentEstimatedByteCount
        self.peakEstimatedByteCount = peakEstimatedByteCount
        self.liveLeaseCount = liveLeaseCount
        self.peakLiveLeaseCount = peakLiveLeaseCount
        self.processPhysicalFootprintBytes = processPhysicalFootprintBytes
        self.peakProcessPhysicalFootprintBytes = peakProcessPhysicalFootprintBytes
        self.metalDeviceAllocationBytes = metalDeviceAllocationBytes
        self.peakMetalDeviceAllocationBytes = peakMetalDeviceAllocationBytes
    }
}

/// A thread-safe accounting ledger for explicit resource admission, phase changes, and retirement.
/// Keep a lease for as long as the corresponding allocation remains live. A canceled or released
/// lease cannot be reused by a late asynchronous completion.
public final class ResourceResidencyBudget: @unchecked Sendable {
    private struct Counters {
        var logical = 0
        var estimated = 0
        var peakLogical = 0
        var peakEstimated = 0

        var usage: ResourceResidencyPhaseUsage {
            ResourceResidencyPhaseUsage(logicalByteCount: logical, estimatedByteCount: estimated,
                                        peakLogicalByteCount: peakLogical, peakEstimatedByteCount: peakEstimated)
        }
    }

    private struct Record {
        var phase: ResourceResidencyPhase
        var estimate: ResourceResidencyEstimate
        var obsolete = false
    }

    public let limits: ResourceResidencyBudgetLimits

    private let identifier = UUID()
    private let lock = NSLock()
    private var records: [UUID: Record] = [:]
    private var counters = Dictionary(uniqueKeysWithValues: ResourceResidencyPhase.allCases.map { ($0, Counters()) })
    private var currentLogicalBytes = 0
    private var peakLogicalBytes = 0
    private var currentEstimatedBytes = 0
    private var peakEstimatedBytes = 0
    private var peakLiveLeaseCount = 0
    private var processPhysicalFootprintBytes: UInt64?
    private var peakProcessPhysicalFootprintBytes: UInt64?
    private var metalDeviceAllocationBytes: UInt64?
    private var peakMetalDeviceAllocationBytes: UInt64?

    public init(limits: ResourceResidencyBudgetLimits) {
        self.limits = limits
    }

    public struct Admission: Sendable {
        public let estimate: ResourceResidencyEstimate
        public let phase: ResourceResidencyPhase

        public init(_ estimate: ResourceResidencyEstimate, to phase: ResourceResidencyPhase) {
            self.estimate = estimate
            self.phase = phase
        }
    }

    /// Hard per-call limit, independent of the ledger's long-lived lease limit.
    public static let maximumAdmissionBatch = 256

    /// Reserves a logical payload and estimated charge before work enters the selected phase.
    public func admit(_ estimate: ResourceResidencyEstimate,
                      to phase: ResourceResidencyPhase) throws -> ResourceResidencyLease {
        lock.lock()
        defer { lock.unlock() }

        guard records.count < limits.maximumLiveLeaseCount else {
            throw ResourceResidencyBudgetError.leaseCountBudgetExceeded(limit: limits.maximumLiveLeaseCount)
        }

        let nextPhaseEstimated = try adding(counters[phase]!.estimated, estimate.estimatedByteCount)
        guard nextPhaseEstimated <= limits.estimatedLimit(for: phase) else {
            throw ResourceResidencyBudgetError.phaseBudgetExceeded(
                phase: phase, requiredEstimatedByteCount: nextPhaseEstimated,
                limit: limits.estimatedLimit(for: phase)
            )
        }
        let nextEstimated = try adding(currentEstimatedBytes, estimate.estimatedByteCount)
        guard nextEstimated <= limits.maximumTotalEstimatedBytes else {
            throw ResourceResidencyBudgetError.totalEstimatedBudgetExceeded(
                requiredEstimatedByteCount: nextEstimated, limit: limits.maximumTotalEstimatedBytes
            )
        }
        let nextLogical = try adding(currentLogicalBytes, estimate.logicalByteCount)
        guard nextLogical <= limits.maximumTotalLogicalBytes else {
            throw ResourceResidencyBudgetError.logicalBudgetExceeded(
                requiredLogicalByteCount: nextLogical, limit: limits.maximumTotalLogicalBytes
            )
        }

        let leaseID = UUID()
        records[leaseID] = Record(phase: phase, estimate: estimate)
        add(estimate, to: phase)
        currentLogicalBytes = nextLogical
        peakLogicalBytes = max(peakLogicalBytes, currentLogicalBytes)
        currentEstimatedBytes = nextEstimated
        peakEstimatedBytes = max(peakEstimatedBytes, currentEstimatedBytes)
        peakLiveLeaseCount = max(peakLiveLeaseCount, records.count)
        return ResourceResidencyLease(owner: self, budgetID: identifier, id: leaseID)
    }

    /// Simultaneously reserve a complete allocation set (including cross-phase
    /// overlap) before starting any allocation. Failed admission changes no
    /// counters, high-water values or lease ownership. Returned leases match
    /// input order and retain their existing individual retirement semantics.
    public func admitBatch(_ admissions: [Admission]) throws -> [ResourceResidencyLease] {
        guard (1...Self.maximumAdmissionBatch).contains(admissions.count) else {
            throw ResourceResidencyBudgetError.invalidAdmissionBatch
        }
        lock.lock()
        defer { lock.unlock() }

        guard admissions.count <= limits.maximumLiveLeaseCount - records.count else {
            throw ResourceResidencyBudgetError.leaseCountBudgetExceeded(limit: limits.maximumLiveLeaseCount)
        }

        var nextPhase = counters.mapValues { $0.estimated }
        var nextEstimated = currentEstimatedBytes
        var nextLogical = currentLogicalBytes
        for admission in admissions {
            let estimate = admission.estimate, phase = admission.phase
            let required = try adding(nextPhase[phase]!, estimate.estimatedByteCount)
            guard required <= limits.estimatedLimit(for: phase) else {
                throw ResourceResidencyBudgetError.phaseBudgetExceeded(
                    phase: phase, requiredEstimatedByteCount: required,
                    limit: limits.estimatedLimit(for: phase)
                )
            }
            nextPhase[phase] = required
            nextEstimated = try adding(nextEstimated, estimate.estimatedByteCount)
            guard nextEstimated <= limits.maximumTotalEstimatedBytes else {
                throw ResourceResidencyBudgetError.totalEstimatedBudgetExceeded(
                    requiredEstimatedByteCount: nextEstimated, limit: limits.maximumTotalEstimatedBytes
                )
            }
            nextLogical = try adding(nextLogical, estimate.logicalByteCount)
            guard nextLogical <= limits.maximumTotalLogicalBytes else {
                throw ResourceResidencyBudgetError.logicalBudgetExceeded(
                    requiredLogicalByteCount: nextLogical, limit: limits.maximumTotalLogicalBytes
                )
            }
        }

        var leases = [ResourceResidencyLease]()
        leases.reserveCapacity(admissions.count)
        for admission in admissions {
            let leaseID = UUID()
            records[leaseID] = Record(phase: admission.phase, estimate: admission.estimate)
            add(admission.estimate, to: admission.phase)
            leases.append(ResourceResidencyLease(owner: self, budgetID: identifier, id: leaseID))
        }
        currentLogicalBytes = nextLogical
        peakLogicalBytes = max(peakLogicalBytes, currentLogicalBytes)
        currentEstimatedBytes = nextEstimated
        peakEstimatedBytes = max(peakEstimatedBytes, currentEstimatedBytes)
        peakLiveLeaseCount = max(peakLiveLeaseCount, records.count)
        return leases
    }

    /// Atomically changes a live lease's phase and charge. Returns false for a stale lease.
    /// When replacing a resource, admit the new lease first and move the old lease to retirement;
    /// both remain charged until the old resource is actually released.
    @discardableResult
    public func transition(_ lease: ResourceResidencyLease, to phase: ResourceResidencyPhase,
                           estimate: ResourceResidencyEstimate) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard lease.budgetID == identifier, var record = records[lease.id], !record.obsolete else { return false }

        let oldChargeInDestination = record.phase == phase ? record.estimate.estimatedByteCount : 0
        let destinationBase = counters[phase]!.estimated - oldChargeInDestination
        let nextPhaseEstimated = try adding(destinationBase, estimate.estimatedByteCount)
        guard nextPhaseEstimated <= limits.estimatedLimit(for: phase) else {
            throw ResourceResidencyBudgetError.phaseBudgetExceeded(
                phase: phase, requiredEstimatedByteCount: nextPhaseEstimated,
                limit: limits.estimatedLimit(for: phase)
            )
        }
        let nextEstimated = try adding(currentEstimatedBytes - record.estimate.estimatedByteCount,
                                       estimate.estimatedByteCount)
        guard nextEstimated <= limits.maximumTotalEstimatedBytes else {
            throw ResourceResidencyBudgetError.totalEstimatedBudgetExceeded(
                requiredEstimatedByteCount: nextEstimated, limit: limits.maximumTotalEstimatedBytes
            )
        }
        let nextLogical = try adding(currentLogicalBytes - record.estimate.logicalByteCount,
                                     estimate.logicalByteCount)
        guard nextLogical <= limits.maximumTotalLogicalBytes else {
            throw ResourceResidencyBudgetError.logicalBudgetExceeded(
                requiredLogicalByteCount: nextLogical, limit: limits.maximumTotalLogicalBytes
            )
        }

        remove(record.estimate, from: record.phase)
        record.phase = phase
        record.estimate = estimate
        records[lease.id] = record
        add(estimate, to: phase)
        currentLogicalBytes = nextLogical
        peakLogicalBytes = max(peakLogicalBytes, currentLogicalBytes)
        currentEstimatedBytes = nextEstimated
        peakEstimatedBytes = max(peakEstimatedBytes, currentEstimatedBytes)
        return true
    }

    /// Move one complete resident generation without changing its aggregate charge.
    /// Validate the whole set first so a failed replacement cannot partly retire a table.
    package func retireResidents(_ leases: [ResourceResidencyLease]) throws -> Bool {
        guard leases.count <= limits.maximumLiveLeaseCount else { return false }
        lock.lock()
        defer { lock.unlock() }
        var ids = Set<UUID>()
        var required = counters[.inFlightRetirement]!.estimated
        for lease in leases {
            guard lease.budgetID == identifier, ids.insert(lease.id).inserted,
                  let record = records[lease.id], record.phase == .resident else { return false }
            required = try adding(required, record.estimate.estimatedByteCount)
        }
        guard required <= limits.maximumInFlightRetirementEstimatedBytes else {
            throw ResourceResidencyBudgetError.phaseBudgetExceeded(
                phase: .inFlightRetirement, requiredEstimatedByteCount: required,
                limit: limits.maximumInFlightRetirementEstimatedBytes)
        }
        for id in ids {
            let estimate = records[id]!.estimate
            remove(estimate, from: .resident)
            add(estimate, to: .inFlightRetirement)
            records[id]!.phase = .inFlightRetirement
        }
        return true
    }

    /// Marks pending decode or staging work obsolete. Its charge remains until the work and any
    /// associated allocation have ended and the owner calls `release`. Resident allocations must
    /// be retired or released. A late completion using the canceled lease is rejected by `transition`.
    @discardableResult
    public func cancel(_ lease: ResourceResidencyLease) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard lease.budgetID == identifier, var record = records[lease.id], !record.obsolete,
              record.phase == .decodePeak || record.phase == .staging else { return false }
        record.obsolete = true
        records[lease.id] = record
        return true
    }

    /// Releases a charge after its allocation or in-flight use has ended.
    @discardableResult
    public func release(_ lease: ResourceResidencyLease) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard lease.budgetID == identifier, let record = records[lease.id] else { return false }
        removeRecord(lease.id, record: record)
        return true
    }

    /// Records a process or device aggregate reading independently of caller-estimated charges.
    public func record(_ measurement: ResourceResidencyMeasurement) {
        lock.lock()
        defer { lock.unlock() }
        recordLocked(measurement)
    }

    private func recordLocked(_ measurement: ResourceResidencyMeasurement) {
        switch measurement.source {
        case .processPhysicalFootprint:
            processPhysicalFootprintBytes = measurement.byteCount
            peakProcessPhysicalFootprintBytes = max(peakProcessPhysicalFootprintBytes ?? 0, measurement.byteCount)
        case .metalDeviceAllocation:
            metalDeviceAllocationBytes = measurement.byteCount
            peakMetalDeviceAllocationBytes = max(peakMetalDeviceAllocationBytes ?? 0, measurement.byteCount)
        }
    }

    public var snapshot: ResourceResidencyBudgetSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return snapshotLocked()
    }

    /// After stopping admission and dropping owned resources, wait for outstanding
    /// owners to release their leases. Returns a point-in-time empty snapshot or
    /// nil on timeout. Nonpositive timeouts check once. This never closes admission,
    /// forces a release or waits for unrelated physical memory to return to the OS.
    public func waitForDrain(timeout: Duration) async throws -> ResourceResidencyBudgetSnapshot? {
        let start = ContinuousClock.now
        while true {
            try Task.checkCancellation()
            let drained = lock.withLock { () -> ResourceResidencyBudgetSnapshot? in
                guard records.isEmpty, currentLogicalBytes == 0, currentEstimatedBytes == 0 else { return nil }
                return snapshotLocked()
            }
            try Task.checkCancellation()
            if timeout <= .zero { return drained }
            // A delayed wake must not credit a release observed after the deadline.
            let elapsed = start.duration(to: .now)
            guard timeout > elapsed else { return nil }
            if let drained { return drained }
            // Poll only during teardown. Keep lease release free of waiter lists
            // and avoid blocking the executor that may own the last reference.
            try await Task.sleep(for: min(.milliseconds(5), timeout - elapsed))
        }
    }

    /// Replace both readings and capture the ledger in one critical section.
    /// A failed read invalidates the current value but preserves its high-water mark.
    package func snapshot(processBytes: UInt64?, metalBytes: UInt64?) -> ResourceResidencyBudgetSnapshot {
        lock.lock()
        defer { lock.unlock() }
        processPhysicalFootprintBytes = nil
        metalDeviceAllocationBytes = nil
        if let processBytes {
            recordLocked(.init(source: .processPhysicalFootprint, byteCount: processBytes))
        }
        if let metalBytes {
            recordLocked(.init(source: .metalDeviceAllocation, byteCount: metalBytes))
        }
        return snapshotLocked()
    }

    private func snapshotLocked() -> ResourceResidencyBudgetSnapshot {
        let phaseUsage = Dictionary(uniqueKeysWithValues: counters.map { ($0.key, $0.value.usage) })
        return ResourceResidencyBudgetSnapshot(
            phases: phaseUsage,
            currentLogicalByteCount: currentLogicalBytes,
            peakLogicalByteCount: peakLogicalBytes,
            currentEstimatedByteCount: currentEstimatedBytes,
            peakEstimatedByteCount: peakEstimatedBytes,
            liveLeaseCount: records.count,
            peakLiveLeaseCount: peakLiveLeaseCount,
            processPhysicalFootprintBytes: processPhysicalFootprintBytes,
            peakProcessPhysicalFootprintBytes: peakProcessPhysicalFootprintBytes,
            metalDeviceAllocationBytes: metalDeviceAllocationBytes,
            peakMetalDeviceAllocationBytes: peakMetalDeviceAllocationBytes
        )
    }

    private func add(_ estimate: ResourceResidencyEstimate, to phase: ResourceResidencyPhase) {
        var value = counters[phase]!
        value.logical += estimate.logicalByteCount
        value.estimated += estimate.estimatedByteCount
        value.peakLogical = max(value.peakLogical, value.logical)
        value.peakEstimated = max(value.peakEstimated, value.estimated)
        counters[phase] = value
    }

    private func remove(_ estimate: ResourceResidencyEstimate, from phase: ResourceResidencyPhase) {
        var value = counters[phase]!
        value.logical -= estimate.logicalByteCount
        value.estimated -= estimate.estimatedByteCount
        counters[phase] = value
    }

    private func removeRecord(_ id: UUID, record: Record) {
        remove(record.estimate, from: record.phase)
        currentLogicalBytes -= record.estimate.logicalByteCount
        currentEstimatedBytes -= record.estimate.estimatedByteCount
        records.removeValue(forKey: id)
    }

    private func adding(_ current: Int, _ addition: Int) throws -> Int {
        let (result, overflow) = current.addingReportingOverflow(addition)
        guard !overflow else { throw ResourceResidencyBudgetError.counterOverflow }
        return result
    }
}

/// A scoped charge token. Keeping it alive keeps its ledger record available for later transitions.
public final class ResourceResidencyLease: @unchecked Sendable {
    fileprivate let budgetID: UUID
    fileprivate let id: UUID
    private let owner: ResourceResidencyBudget

    fileprivate init(owner: ResourceResidencyBudget, budgetID: UUID, id: UUID) {
        self.owner = owner
        self.budgetID = budgetID
        self.id = id
    }

    deinit {
        _ = owner.release(self)
    }
}

private extension ResourceResidencyPhase {
    static let allCases: [Self] = [.decodePeak, .staging, .resident, .inFlightRetirement]
}
