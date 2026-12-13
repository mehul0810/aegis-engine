/// Divides one resource-pressure sample between optional physics and streaming.
/// The caller owns mandatory work and the residency ledger. Estimates describe
/// admission decisions, not physical memory freed or reserved.
public struct OptionalWorkOrchestrator: Sendable {
    public struct Plan: Equatable, Sendable {
        public let physicsMaxActive: Int
        public let physicsMaxChanges: Int
        public let streamingAdmissionBytes: UInt64
        public let streamingAdmissionDeferral: ResourcePressurePolicy.AdmissionDeferral
        public let physicsAdmissionGranted: Bool

        /// Applies the shared plan's bounded streaming share to the memory policy.
        /// Existing resident trim requests and non-normal memory decisions are preserved.
        public func streamingPressureDecision(from pressure: ResourcePressurePolicy.Decision)
            -> ResourcePressurePolicy.Decision {
            pressure.limitingOptionalAdmission(to: streamingAdmissionBytes,
                                              whenEmpty: streamingAdmissionDeferral)
        }
    }
    public let maximumPhysicsBodies: Int
    public let maximumPhysicsChanges: Int
    public let cpuWarningRatio: Double
    public let cpuCriticalRatio: Double

    /// CPU ratio is measured work time divided by its frozen frame budget.
    public init?(maximumPhysicsBodies: Int, maximumPhysicsChanges: Int,
                 cpuWarningRatio: Double, cpuCriticalRatio: Double) {
        guard (0...256).contains(maximumPhysicsBodies), (0...512).contains(maximumPhysicsChanges),
              cpuWarningRatio.isFinite, cpuCriticalRatio.isFinite,
              cpuWarningRatio > 0, cpuWarningRatio < cpuCriticalRatio,
              cpuCriticalRatio <= 10 else { return nil }
        self.maximumPhysicsBodies = maximumPhysicsBodies
        self.maximumPhysicsChanges = maximumPhysicsChanges
        self.cpuWarningRatio = cpuWarningRatio
        self.cpuCriticalRatio = cpuCriticalRatio
    }

    /// A missing CPU measurement defers new optional work. A physics estimate is
    /// for one whole body and is prioritized over the one streaming request.
    /// A lower active limit may take several ticks when changes are constrained.
    public func plan(pressure: ResourcePressurePolicy.Decision, cpuRatio: Double?,
                     activePhysics: Int, physicsAdmissionBytes: UInt64,
                     streamingAdmissionBytes: UInt64) -> Plan? {
        guard (0...maximumPhysicsBodies).contains(activePhysics),
              cpuRatio.map({ $0.isFinite && $0 >= 0 && $0 <= 10 }) ?? true else { return nil }
        let cpuCritical = cpuRatio.map { $0 >= cpuCriticalRatio } ?? false
        let cpuWarning = cpuRatio.map { $0 >= cpuWarningRatio } ?? false
        let critical = cpuCritical || pressure.priority == .critical
        let warning = cpuWarning || pressure.priority == .warning
        let target = critical ? 0 : warning ? maximumPhysicsBodies / 2 : maximumPhysicsBodies
        // A physics byte estimate is an admission demand, not the cost of removing
        // or reprioritizing an existing optional body. At the target, LOD may still
        // retire a superseded body and request a fresh grant for its replacement later.
        let canChangePhysics = maximumPhysicsChanges > 0
        let canAdmitPhysics = canChangePhysics && activePhysics < target && physicsAdmissionBytes > 0 &&
            cpuRatio != nil && !cpuWarning && !critical
        guard let shares = pressure.partition(for: [
            .init(admissionBytes: canAdmitPhysics ? physicsAdmissionBytes : 0),
            .init(admissionBytes: streamingAdmissionBytes)
        ]) else { return nil }
        let canAdmit: Bool
        if canAdmitPhysics, case let .allow(bytes) = shares[0].optionalAdmission {
            canAdmit = bytes >= physicsAdmissionBytes
        } else {
            canAdmit = false
        }
        let permitted = min(target, activePhysics + (canAdmit ? 1 : 0))
        let excess = max(0, activePhysics - permitted)
        let changes: Int
        if excess > 0 {
            changes = min(maximumPhysicsChanges, excess)
        } else if canAdmit {
            changes = 1
        } else if canChangePhysics && activePhysics > 0 && activePhysics >= target {
            // Selection may have changed while the active set remains at its target.
            // Permit bounded demotion without spending bytes for a body not created yet.
            changes = 1
        } else {
            changes = 0
        }
        let stream: UInt64
        let streamDeferral: ResourcePressurePolicy.AdmissionDeferral
        if cpuRatio == nil {
            stream = 0
            streamDeferral = .telemetryUnavailable
        } else if cpuWarning || critical {
            stream = 0
            streamDeferral = .disabledByPolicy
        } else if case let .allow(bytes) = shares[1].optionalAdmission,
                  streamingAdmissionBytes > 0, bytes >= streamingAdmissionBytes {
            stream = streamingAdmissionBytes
            streamDeferral = .budgetExhausted
        } else if case let .deferAdmission(reason) = shares[1].optionalAdmission {
            stream = 0
            streamDeferral = reason
        } else {
            stream = 0
            streamDeferral = .budgetExhausted
        }
        return Plan(physicsMaxActive: permitted, physicsMaxChanges: changes,
                    streamingAdmissionBytes: stream, streamingAdmissionDeferral: streamDeferral,
                    physicsAdmissionGranted: canAdmit && changes > 0 && excess == 0 && permitted > 0)
    }
}
