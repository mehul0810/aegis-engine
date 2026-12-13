import Foundation

/// Stateful, platform-neutral advice for optional memory work.
///
/// This policy reads the existing residency ledger and its separate process and Metal
/// measurements. It does not allocate, evict resources, choose a quality profile, or change
/// gameplay. Callers retain ownership of mandatory resources and can use `QualityProfileAdvisor`
/// for game-authored, measured profile choices.
public struct ResourcePressurePolicy: Sendable {
    public enum Priority: Int, Equatable, Sendable {
        case normal
        case warning
        case critical
    }

    public enum SystemPressure: Int, Equatable, Sendable {
        case normal
        case warning
        case critical
    }

    public struct Signals: OptionSet, Equatable, Sendable {
        public let rawValue: UInt8

        public init(rawValue: UInt8) { self.rawValue = rawValue }

        public static let engineEstimate = Self(rawValue: 1 << 0)
        public static let processFootprint = Self(rawValue: 1 << 1)
        public static let metalAllocation = Self(rawValue: 1 << 2)
        public static let systemPressure = Self(rawValue: 1 << 3)
    }

    /// Byte thresholds for one distinct signal. Recovery requires the signal to reach its
    /// low-water mark; warning and critical entries apply at or above their thresholds.
    public struct ByteThresholds: Equatable, Sendable {
        public let lowWaterBytes: UInt64
        public let warningBytes: UInt64
        public let criticalBytes: UInt64

        public init?(lowWaterBytes: UInt64, warningBytes: UInt64, criticalBytes: UInt64) {
            guard lowWaterBytes < warningBytes, warningBytes < criticalBytes else { return nil }
            self.lowWaterBytes = lowWaterBytes
            self.warningBytes = warningBytes
            self.criticalBytes = criticalBytes
        }
    }

    public struct Configuration: Sendable {
        public let budgetLimits: ResourceResidencyBudgetLimits
        public let engineEstimateThresholds: ByteThresholds
        public let processFootprintThresholds: ByteThresholds?
        public let metalAllocationThresholds: ByteThresholds?
        public let observesSystemPressure: Bool
        public let maximumOptionalAdmissionEstimatedBytes: UInt64
        public let maximumResidencyReductionEstimatedBytes: UInt64
        public let minimumRecoverySamples: UInt32
        public let recoveryCooldownNanoseconds: UInt64

        public init?(budgetLimits: ResourceResidencyBudgetLimits,
                     engineEstimateThresholds: ByteThresholds,
                     maximumOptionalAdmissionEstimatedBytes: UInt64,
                     maximumResidencyReductionEstimatedBytes: UInt64,
                     minimumRecoverySamples: UInt32,
                     recoveryCooldownNanoseconds: UInt64,
                     processFootprintThresholds: ByteThresholds? = nil,
                     metalAllocationThresholds: ByteThresholds? = nil,
                     observesSystemPressure: Bool = true) {
            guard budgetLimits.maximumTotalEstimatedBytes > 0,
                  engineEstimateThresholds.criticalBytes <= UInt64(budgetLimits.maximumTotalEstimatedBytes),
                  maximumOptionalAdmissionEstimatedBytes <= UInt64(budgetLimits.maximumTotalEstimatedBytes),
                  budgetLimits.maximumResidentEstimatedBytes >= 0,
                  maximumResidencyReductionEstimatedBytes <= UInt64(budgetLimits.maximumResidentEstimatedBytes),
                  minimumRecoverySamples > 0 else { return nil }
            self.budgetLimits = budgetLimits
            self.engineEstimateThresholds = engineEstimateThresholds
            self.processFootprintThresholds = processFootprintThresholds
            self.metalAllocationThresholds = metalAllocationThresholds
            self.observesSystemPressure = observesSystemPressure
            self.maximumOptionalAdmissionEstimatedBytes = maximumOptionalAdmissionEstimatedBytes
            self.maximumResidencyReductionEstimatedBytes = maximumResidencyReductionEstimatedBytes
            self.minimumRecoverySamples = minimumRecoverySamples
            self.recoveryCooldownNanoseconds = recoveryCooldownNanoseconds
        }
    }

    /// Injected inputs only. The ledger's estimated bytes, process footprint, and Metal
    /// allocation remain separate values and are never summed.
    public struct Telemetry: Sendable {
        public let residency: ResourceResidencyBudgetSnapshot?
        public let systemPressure: SystemPressure?
        public let monotonicTimeNanoseconds: UInt64

        public init(residency: ResourceResidencyBudgetSnapshot?,
                    systemPressure: SystemPressure?, monotonicTimeNanoseconds: UInt64) {
            self.residency = residency
            self.systemPressure = systemPressure
            self.monotonicTimeNanoseconds = monotonicTimeNanoseconds
        }
    }

    public enum Status: Equatable, Sendable {
        case withinBudget
        case pressureDetected
        case telemetryUnavailable
        case recoveryPending
    }

    public enum AdmissionDeferral: Equatable, Sendable {
        case warningPressure
        case criticalPressure
        case telemetryUnavailable
        case budgetExhausted
        case disabledByPolicy
    }

    public enum OptionalAdmission: Equatable, Sendable {
        /// An optional item may proceed only when its caller estimate is within this limit;
        /// `ResourceResidencyBudget.admit` remains authoritative for actual ledger admission.
        case allow(upToEstimatedBytes: UInt64)
        case deferAdmission(AdmissionDeferral)
    }

    public enum ResidencyReduction: Equatable, Sendable {
        case none
        /// A request ceiling for subsystem-owned noncritical resources. This is not an estimate
        /// of physical bytes freed and does not authorize eviction by itself.
        case request(upToEstimatedBytes: UInt64)
    }

    /// One owner's next whole optional admission and its next safe trim candidate.
    /// Zero means the owner has no work of that kind. Omit mandatory resources.
    public struct OptionalDemand: Equatable, Sendable {
        public let admissionBytes: UInt64
        public let reductionBytes: UInt64

        public init(admissionBytes: UInt64 = 0, reductionBytes: UInt64 = 0) {
            self.admissionBytes = admissionBytes
            self.reductionBytes = reductionBytes
        }
    }

    public struct Decision: Equatable, Sendable {
        public let priority: Priority
        public let observedPriority: Priority
        public let activeSignals: Signals
        public let missingSignals: Signals
        public let status: Status
        public let optionalAdmission: OptionalAdmission
        public let residencyReduction: ResidencyReduction
        public let recoverySamples: UInt32
        public let sampledAtMonotonicNanoseconds: UInt64

        public static let maximumOwners = 32

        /// Whether this decision's source sample is no older than the caller's inclusive limit.
        /// A sample from the future is never fresh.
        public func isFresh(at monotonicTimeNanoseconds: UInt64,
                            maximumAgeNanoseconds: UInt64) -> Bool {
            guard monotonicTimeNanoseconds >= sampledAtMonotonicNanoseconds else { return false }
            return monotonicTimeNanoseconds - sampledAtMonotonicNanoseconds <= maximumAgeNanoseconds
        }

        /// Expired decisions preserve observed pressure and safe reduction requests while
        /// blocking new admissions. Future-dated decisions are untrusted and become neutral
        /// unavailable samples, also without granting admissions.
        public func rejectingStaleTelemetry(at monotonicTimeNanoseconds: UInt64,
                                            maximumAgeNanoseconds: UInt64) -> Decision {
            guard !isFresh(at: monotonicTimeNanoseconds, maximumAgeNanoseconds: maximumAgeNanoseconds) else {
                return self
            }
            let isFutureDated = monotonicTimeNanoseconds < sampledAtMonotonicNanoseconds
            return Decision(priority: isFutureDated ? .normal : priority,
                            observedPriority: isFutureDated ? .normal : observedPriority,
                            activeSignals: isFutureDated ? [] : activeSignals,
                            missingSignals: missingSignals,
                            status: .telemetryUnavailable,
                            optionalAdmission: .deferAdmission(.telemetryUnavailable),
                            residencyReduction: isFutureDated ? .none : residencyReduction,
                            recoverySamples: isFutureDated ? 0 : recoverySamples,
                            sampledAtMonotonicNanoseconds: sampledAtMonotonicNanoseconds)
        }

        /// Fails closed when a timed consumer cannot provide an application timestamp.
        /// Neither cached pressure nor caller-supplied reduction advice remains actionable.
        func deferringAllOptionalWorkForUnavailableTelemetry() -> Decision {
            Decision(priority: .normal, observedPriority: .normal, activeSignals: [],
                     missingSignals: missingSignals, status: .telemetryUnavailable,
                     optionalAdmission: .deferAdmission(.telemetryUnavailable),
                     residencyReduction: .none, recoverySamples: 0,
                     sampledAtMonotonicNanoseconds: sampledAtMonotonicNanoseconds)
        }

        /// Split one sample once across owners, highest priority first. Admit in order,
        /// trim in reverse, and skip whole requests that cannot fit. Results correspond
        /// to the input positions. The ledger must still admit every allocation.
        public func partition(for owners: [OptionalDemand]) -> [Decision]? {
            guard owners.count <= Self.maximumOwners else { return nil }
            var result = Array(repeating: self, count: owners.count)
            if case .allow(var remaining) = optionalAdmission {
                for index in owners.indices {
                    let bytes = owners[index].admissionBytes
                    if bytes > 0 && bytes <= remaining {
                        result[index] = scoped(.allow(upToEstimatedBytes: bytes), .none)
                        remaining -= bytes
                    } else {
                        result[index] = scoped(.deferAdmission(.budgetExhausted), .none)
                    }
                }
            } else if case .request(var remaining) = residencyReduction {
                for index in owners.indices.reversed() {
                    let bytes = owners[index].reductionBytes
                    if bytes > 0 && bytes <= remaining {
                        result[index] = scoped(optionalAdmission, .request(upToEstimatedBytes: bytes))
                        remaining -= bytes
                    } else {
                        result[index] = scoped(optionalAdmission, .none)
                    }
                }
            }
            return result
        }

        /// Narrows an existing admission grant for one owner without widening the
        /// pressure policy's limit or discarding its independent residency reduction.
        /// A zero ceiling defers new work while still allowing the owner to retain
        /// already-resident resources and honor a separate safe-trim request.
        public func limitingOptionalAdmission(to maximumEstimatedBytes: UInt64,
                                              whenEmpty reason: AdmissionDeferral = .budgetExhausted) -> Decision {
            guard case let .allow(upToEstimatedBytes: currentLimit) = optionalAdmission else { return self }
            let limit = min(currentLimit, maximumEstimatedBytes)
            let admission: OptionalAdmission = limit > 0
                ? .allow(upToEstimatedBytes: limit)
                : .deferAdmission(reason)
            return scoped(admission, residencyReduction)
        }

        private func scoped(_ admission: OptionalAdmission, _ reduction: ResidencyReduction) -> Decision {
            Decision(priority: priority, observedPriority: observedPriority,
                     activeSignals: activeSignals, missingSignals: missingSignals, status: status,
                     optionalAdmission: admission, residencyReduction: reduction, recoverySamples: recoverySamples,
                     sampledAtMonotonicNanoseconds: sampledAtMonotonicNanoseconds)
        }

        fileprivate init(priority: Priority, observedPriority: Priority,
                         activeSignals: Signals, missingSignals: Signals, status: Status,
                         optionalAdmission: OptionalAdmission,
                         residencyReduction: ResidencyReduction, recoverySamples: UInt32,
                         sampledAtMonotonicNanoseconds: UInt64) {
            self.priority = priority
            self.observedPriority = observedPriority
            self.activeSignals = activeSignals
            self.missingSignals = missingSignals
            self.status = status
            self.optionalAdmission = optionalAdmission
            self.residencyReduction = residencyReduction
            self.recoverySamples = recoverySamples
            self.sampledAtMonotonicNanoseconds = sampledAtMonotonicNanoseconds
        }
    }

    private let configuration: Configuration
    private var priority: Priority = .normal
    private var escalationTimeNanoseconds: UInt64?
    /// Maximum timestamp accepted so far. Duplicate or out-of-order samples cannot move it back.
    private var timeHighWaterNanoseconds: UInt64?
    private var recoverySamples: UInt32 = 0

    public init(configuration: Configuration) {
        self.configuration = configuration
    }

    /// Evaluates one sample without allocation or side effects. Call serially from a policy or
    /// control path, not from the render hot path. Escalation is immediate; recovery requires
    /// complete low-water samples plus the configured cooldown.
    public mutating func evaluate(_ telemetry: Telemetry) -> Decision {
        var observedPriority: Priority = .normal
        var activeSignals: Signals = []
        var missingSignals: Signals = []
        var belowAllLowWaterMarks = true

        let residency = telemetry.residency
        if let residency {
            observe(UInt64(max(0, residency.currentEstimatedByteCount)),
                    thresholds: configuration.engineEstimateThresholds, signal: .engineEstimate,
                    priority: &observedPriority, activeSignals: &activeSignals,
                    belowAllLowWaterMarks: &belowAllLowWaterMarks)

            if let thresholds = configuration.processFootprintThresholds {
                observe(residency.processPhysicalFootprintBytes, thresholds: thresholds,
                        signal: .processFootprint, priority: &observedPriority,
                        activeSignals: &activeSignals, missingSignals: &missingSignals,
                        belowAllLowWaterMarks: &belowAllLowWaterMarks)
            }
            if let thresholds = configuration.metalAllocationThresholds {
                observe(residency.metalDeviceAllocationBytes, thresholds: thresholds,
                        signal: .metalAllocation, priority: &observedPriority,
                        activeSignals: &activeSignals, missingSignals: &missingSignals,
                        belowAllLowWaterMarks: &belowAllLowWaterMarks)
            }
        } else {
            missingSignals.insert(.engineEstimate)
            if configuration.processFootprintThresholds != nil { missingSignals.insert(.processFootprint) }
            if configuration.metalAllocationThresholds != nil { missingSignals.insert(.metalAllocation) }
            belowAllLowWaterMarks = false
        }
        if configuration.observesSystemPressure {
            guard let level = telemetry.systemPressure else {
                missingSignals.insert(.systemPressure)
                belowAllLowWaterMarks = false
                return finish(telemetry, residency: residency, observedPriority: observedPriority,
                              activeSignals: activeSignals, missingSignals: missingSignals,
                              belowAllLowWaterMarks: belowAllLowWaterMarks)
            }
            switch level {
            case .normal: break
            case .warning:
                observedPriority = max(observedPriority, .warning)
                activeSignals.insert(.systemPressure)
                belowAllLowWaterMarks = false
            case .critical:
                observedPriority = .critical
                activeSignals.insert(.systemPressure)
                belowAllLowWaterMarks = false
            }
        }

        return finish(telemetry, residency: residency, observedPriority: observedPriority,
                      activeSignals: activeSignals, missingSignals: missingSignals,
                      belowAllLowWaterMarks: belowAllLowWaterMarks)
    }

    private func observe(_ value: UInt64?, thresholds: ByteThresholds, signal: Signals,
                         priority: inout Priority, activeSignals: inout Signals,
                         missingSignals: inout Signals, belowAllLowWaterMarks: inout Bool) {
        guard let value else {
            missingSignals.insert(signal)
            belowAllLowWaterMarks = false
            return
        }
        observe(value, thresholds: thresholds, signal: signal, priority: &priority,
                activeSignals: &activeSignals, belowAllLowWaterMarks: &belowAllLowWaterMarks)
    }

    private func observe(_ value: UInt64, thresholds: ByteThresholds, signal: Signals,
                         priority: inout Priority, activeSignals: inout Signals,
                         belowAllLowWaterMarks: inout Bool) {
        if value >= thresholds.criticalBytes {
            priority = .critical
            activeSignals.insert(signal)
        } else if value >= thresholds.warningBytes {
            priority = max(priority, .warning)
            activeSignals.insert(signal)
        }
        if value > thresholds.lowWaterBytes { belowAllLowWaterMarks = false }
    }

    private mutating func finish(_ telemetry: Telemetry, residency: ResourceResidencyBudgetSnapshot?,
                                 observedPriority: Priority, activeSignals: Signals,
                                 missingSignals: Signals, belowAllLowWaterMarks: Bool) -> Decision {
        let complete = missingSignals.isEmpty
        let requestedPriority = complete ? observedPriority : max(observedPriority, .warning)
        let previousHighWater = timeHighWaterNanoseconds
        let freshSample = previousHighWater.map { telemetry.monotonicTimeNanoseconds > $0 } ?? true
        let sampleHighWater = previousHighWater.map {
            max($0, telemetry.monotonicTimeNanoseconds)
        } ?? telemetry.monotonicTimeNanoseconds
        if freshSample {
            timeHighWaterNanoseconds = telemetry.monotonicTimeNanoseconds
        }

        if requestedPriority.rawValue > priority.rawValue {
            priority = requestedPriority
            // A stale critical reading still escalates immediately, but its timestamp cannot
            // move the cooldown origin behind the latest accepted monotonic time.
            escalationTimeNanoseconds = sampleHighWater
            recoverySamples = 0
        } else if requestedPriority.rawValue < priority.rawValue {
            guard complete, belowAllLowWaterMarks else {
                recoverySamples = 0
                return decision(residency: residency, observedPriority: observedPriority,
                                activeSignals: activeSignals, missingSignals: missingSignals,
                                complete: complete, recoveryPending: complete,
                                sampledAtMonotonicNanoseconds: telemetry.monotonicTimeNanoseconds)
            }
            guard freshSample else {
                return decision(residency: residency, observedPriority: observedPriority,
                                activeSignals: activeSignals, missingSignals: missingSignals,
                                complete: complete, recoveryPending: complete,
                                sampledAtMonotonicNanoseconds: telemetry.monotonicTimeNanoseconds)
            }

            if recoverySamples < configuration.minimumRecoverySamples { recoverySamples += 1 }
            let cooldownElapsed = escalationTimeNanoseconds.map {
                telemetry.monotonicTimeNanoseconds >= $0 &&
                    telemetry.monotonicTimeNanoseconds - $0 >= configuration.recoveryCooldownNanoseconds
            } ?? true
            if recoverySamples >= configuration.minimumRecoverySamples && cooldownElapsed {
                priority = requestedPriority
                recoverySamples = 0
                escalationTimeNanoseconds = nil
            }
        } else {
            recoverySamples = 0
        }

        return decision(residency: residency, observedPriority: observedPriority,
                        activeSignals: activeSignals, missingSignals: missingSignals,
                        complete: complete, recoveryPending: complete && priority.rawValue > observedPriority.rawValue,
                        sampledAtMonotonicNanoseconds: telemetry.monotonicTimeNanoseconds)
    }

    private func decision(residency: ResourceResidencyBudgetSnapshot?,
                          observedPriority: Priority, activeSignals: Signals, missingSignals: Signals,
                          complete: Bool, recoveryPending: Bool,
                          sampledAtMonotonicNanoseconds: UInt64) -> Decision {
        let status: Status
        if observedPriority != .normal {
            status = .pressureDetected
        } else if !complete {
            status = .telemetryUnavailable
        } else if recoveryPending || priority != .normal {
            status = .recoveryPending
        } else {
            status = .withinBudget
        }

        let admission: OptionalAdmission
        if priority == .critical {
            admission = .deferAdmission(.criticalPressure)
        } else if !complete && observedPriority == .normal {
            admission = .deferAdmission(.telemetryUnavailable)
        } else if priority == .warning {
            admission = .deferAdmission(.warningPressure)
        } else if !complete {
            admission = .deferAdmission(.telemetryUnavailable)
        } else if configuration.maximumOptionalAdmissionEstimatedBytes == 0 {
            admission = .deferAdmission(.disabledByPolicy)
        } else if let residency, residency.currentEstimatedByteCount >= 0 {
            let maximum = UInt64(configuration.budgetLimits.maximumTotalEstimatedBytes)
            let current = UInt64(residency.currentEstimatedByteCount)
            let headroom = current < maximum ? maximum - current : 0
            let allowed = min(configuration.maximumOptionalAdmissionEstimatedBytes, headroom)
            admission = allowed > 0 ? .allow(upToEstimatedBytes: allowed) : .deferAdmission(.budgetExhausted)
        } else {
            admission = .deferAdmission(.telemetryUnavailable)
        }

        let reduction: ResidencyReduction
        if observedPriority != .normal, let residency, residency.resident.estimatedByteCount > 0 {
            let residentBytes = UInt64(residency.resident.estimatedByteCount)
            let request = min(configuration.maximumResidencyReductionEstimatedBytes, residentBytes)
            reduction = request > 0 ? .request(upToEstimatedBytes: request) : .none
        } else {
            reduction = .none
        }

        return Decision(priority: priority, observedPriority: observedPriority,
                        activeSignals: activeSignals, missingSignals: missingSignals, status: status,
                        optionalAdmission: admission, residencyReduction: reduction,
                        recoverySamples: recoverySamples,
                        sampledAtMonotonicNanoseconds: sampledAtMonotonicNanoseconds)
    }
}

private func max(_ lhs: ResourcePressurePolicy.Priority, _ rhs: ResourcePressurePolicy.Priority)
    -> ResourcePressurePolicy.Priority {
    lhs.rawValue >= rhs.rawValue ? lhs : rhs
}
