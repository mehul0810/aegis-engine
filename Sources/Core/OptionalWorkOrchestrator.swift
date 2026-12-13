/// Divides one resource-pressure sample between optional physics and streaming.
/// The caller owns mandatory work and the residency ledger. Estimates describe
/// admission decisions, not physical memory freed or reserved.
public struct OptionalWorkOrchestrator: Sendable {
    public struct Plan: Equatable, Sendable {
        public let physicsMaxActive: Int
        public let physicsMaxChanges: Int
        public let streamingAdmissionBytes: UInt64
        public let physicsAdmissionGranted: Bool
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
              cpuRatio.map({ $0.isFinite && $0 >= 0 && $0 <= 10 }) ?? true,
              let shares = pressure.partition(for: [
                .init(admissionBytes: physicsAdmissionBytes),
                .init(admissionBytes: streamingAdmissionBytes)
              ]) else { return nil }
        let cpuCritical = cpuRatio.map { $0 >= cpuCriticalRatio } ?? false
        let cpuWarning = cpuRatio.map { $0 >= cpuWarningRatio } ?? false
        let critical = cpuCritical || pressure.priority == .critical
        let warning = cpuWarning || pressure.priority == .warning
        let target = critical ? 0 : warning ? maximumPhysicsBodies / 2 : maximumPhysicsBodies
        let canAdmit: Bool
        if cpuRatio == nil || cpuWarning || critical || physicsAdmissionBytes == 0 {
            canAdmit = false
        } else if case let .allow(bytes) = shares[0].optionalAdmission {
            canAdmit = bytes >= physicsAdmissionBytes
        } else {
            canAdmit = false
        }
        let permitted = min(target, activePhysics + (canAdmit ? 1 : 0))
        let stream: UInt64
        if cpuRatio != nil, !cpuWarning, !critical,
           case let .allow(bytes) = shares[1].optionalAdmission,
           bytes >= streamingAdmissionBytes {
            stream = streamingAdmissionBytes
        } else { stream = 0 }
        // With no grant, spend changes only on excess residents. LOD removes
        // before promoting, so this cannot fund a distance-driven replacement.
        // One funded change allows either a removal or one new admission.
        let excess = max(0, activePhysics - permitted)
        let changes = min(maximumPhysicsChanges, max(excess, canAdmit ? 1 : 0))
        return Plan(physicsMaxActive: permitted, physicsMaxChanges: changes,
                    streamingAdmissionBytes: stream, physicsAdmissionGranted: canAdmit && changes > 0 && excess == 0 && permitted > 0)
    }
}
