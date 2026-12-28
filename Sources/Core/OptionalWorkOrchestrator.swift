/// Divides one resource-pressure sample between optional physics and streaming.
/// The caller owns mandatory work and the residency ledger. Estimates describe
/// admission decisions, not physical memory freed or reserved.
public struct OptionalWorkOrchestrator: Sendable {
    public struct Plan: Equatable, Sendable {
        public struct PhysicsGrant: Equatable, Sendable {
            public let maxActive: Int
            public let maxChanges: Int
            public let maxAdmissions: Int
            public let admissionGranted: Bool
        }

        /// Point-in-time physics target. Timed-plan consumers apply `physicsGrant(atMonotonicTimeNanoseconds:)`.
        public let physicsMaxActive: Int
        public let physicsMaxChanges: Int
        /// Point-in-time streaming share. Timed-plan consumers apply
        /// `streamingPressureDecision(atMonotonicTimeNanoseconds:)`.
        public let streamingAdmissionBytes: UInt64
        public let streamingAdmissionDeferral: ResourcePressurePolicy.AdmissionDeferral
        /// Point-in-time result; revalidate it with `physicsGrant(atMonotonicTimeNanoseconds:)` before use.
        public let physicsAdmissionGranted: Bool
        private let permitsSimulationDetail: Bool
        private let streamingPressureBasis: ResourcePressurePolicy.Decision
        private let cpuSampledAtMonotonicNanoseconds: UInt64?
        private let maximumSampleAgeNanoseconds: UInt64?

        fileprivate init(physicsMaxActive: Int, physicsMaxChanges: Int,
                         streamingAdmissionBytes: UInt64,
                         streamingAdmissionDeferral: ResourcePressurePolicy.AdmissionDeferral,
                         physicsAdmissionGranted: Bool, permitsSimulationDetail: Bool,
                         streamingPressureBasis: ResourcePressurePolicy.Decision,
                         cpuSampledAtMonotonicNanoseconds: UInt64?,
                         maximumSampleAgeNanoseconds: UInt64?) {
            self.physicsMaxActive = physicsMaxActive
            self.physicsMaxChanges = physicsMaxChanges
            self.streamingAdmissionBytes = streamingAdmissionBytes
            self.streamingAdmissionDeferral = streamingAdmissionDeferral
            self.physicsAdmissionGranted = physicsAdmissionGranted
            self.permitsSimulationDetail = permitsSimulationDetail
            self.streamingPressureBasis = streamingPressureBasis
            self.cpuSampledAtMonotonicNanoseconds = cpuSampledAtMonotonicNanoseconds
            self.maximumSampleAgeNanoseconds = maximumSampleAgeNanoseconds
        }

        /// Revalidates both inputs when the grant is applied, then narrows the memory policy's
        /// admission. Existing resident reduction requests are retained from the pressure owner.
        public func streamingPressureDecision(atMonotonicTimeNanoseconds now: UInt64)
            -> ResourcePressurePolicy.Decision {
            let pressure: ResourcePressurePolicy.Decision
            let cpuSampleIsFresh: Bool
            if let maximumSampleAgeNanoseconds {
                pressure = streamingPressureBasis.rejectingStaleTelemetry(
                    at: now, maximumAgeNanoseconds: maximumSampleAgeNanoseconds)
                if let cpuSampledAtMonotonicNanoseconds, now >= cpuSampledAtMonotonicNanoseconds {
                    cpuSampleIsFresh = now - cpuSampledAtMonotonicNanoseconds <= maximumSampleAgeNanoseconds
                } else {
                    cpuSampleIsFresh = false
                }
            } else {
                pressure = streamingPressureBasis
                cpuSampleIsFresh = true
            }
            let admissionLimit = cpuSampleIsFresh ? streamingAdmissionBytes : 0
            let deferral = cpuSampleIsFresh ? streamingAdmissionDeferral : .telemetryUnavailable
            return pressure.limitingOptionalAdmission(to: admissionLimit, whenEmpty: deferral)
        }

        /// Compatibility overload for untimed plans. Timed plans return neutral unavailable
        /// telemetry because this signature has no timestamp for applying freshness checks.
        public func streamingPressureDecision(from pressure: ResourcePressurePolicy.Decision)
            -> ResourcePressurePolicy.Decision {
            guard maximumSampleAgeNanoseconds == nil else {
                return pressure.deferringAllOptionalWorkForUnavailableTelemetry()
            }
            return pressure.limitingOptionalAdmission(to: streamingAdmissionBytes,
                                                       whenEmpty: streamingAdmissionDeferral)
        }

        private func samplesAreFresh(at now: UInt64) -> Bool {
            guard let maximumSampleAgeNanoseconds else { return true }
            guard let cpuSampledAtMonotonicNanoseconds, now >= cpuSampledAtMonotonicNanoseconds,
                  now - cpuSampledAtMonotonicNanoseconds <= maximumSampleAgeNanoseconds else { return false }
            return streamingPressureBasis.isFresh(at: now, maximumAgeNanoseconds: maximumSampleAgeNanoseconds)
        }

        /// Gates CPU-only detail on already resident entities. No memory or physics admission is implied.
        public func allowsSimulationDetail(atMonotonicTimeNanoseconds now: UInt64) -> Bool {
            permitsSimulationDetail && samplesAreFresh(at: now)
        }

        /// Returns the physics target for the current control tick. An expired timed plan
        /// can keep its reduction target but cannot authorize a new body admission.
        public func physicsGrant(atMonotonicTimeNanoseconds now: UInt64) -> PhysicsGrant {
            let admission = physicsAdmissionGranted && samplesAreFresh(at: now)
            let maxActive = admission || !physicsAdmissionGranted
                ? physicsMaxActive
                : max(0, physicsMaxActive - 1)
            return PhysicsGrant(maxActive: maxActive, maxChanges: physicsMaxChanges,
                                maxAdmissions: admission ? 1 : 0, admissionGranted: admission)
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

    /// A missing CPU measurement defers new optional work. This overload assumes the
    /// caller has already established that both samples are current.
    public func plan(pressure: ResourcePressurePolicy.Decision, cpuRatio: Double?,
                     activePhysics: Int, physicsAdmissionBytes: UInt64,
                     streamingAdmissionBytes: UInt64) -> Plan? {
        plan(pressure: pressure, cpuRatio: cpuRatio, cpuSampleIsFresh: true,
             cpuSampledAtMonotonicNanoseconds: nil, maximumSampleAgeNanoseconds: nil,
             activePhysics: activePhysics, physicsAdmissionBytes: physicsAdmissionBytes,
             streamingAdmissionBytes: streamingAdmissionBytes)
    }

    private func plan(pressure: ResourcePressurePolicy.Decision, cpuRatio: Double?,
                      cpuSampleIsFresh: Bool, cpuSampledAtMonotonicNanoseconds: UInt64?,
                      maximumSampleAgeNanoseconds: UInt64?, activePhysics: Int,
                      physicsAdmissionBytes: UInt64, streamingAdmissionBytes: UInt64) -> Plan? {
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
            cpuRatio != nil && cpuSampleIsFresh && !cpuWarning && !critical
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
        if cpuRatio == nil || (!cpuSampleIsFresh && !cpuWarning && !critical) {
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
                    physicsAdmissionGranted: canAdmit && changes > 0 && excess == 0 && permitted > 0,
                    permitsSimulationDetail: cpuRatio != nil && cpuSampleIsFresh && !warning && !critical
                        && pressure.status == .withinBudget,
                    streamingPressureBasis: pressure,
                    cpuSampledAtMonotonicNanoseconds: cpuSampledAtMonotonicNanoseconds,
                    maximumSampleAgeNanoseconds: maximumSampleAgeNanoseconds)
    }

    /// Plans from timestamped measurements. Freshness uses the same injected monotonic
    /// clock as the resource policy. Expired samples block admissions while retaining
    /// prior warning or critical reductions. Future-dated samples are treated as unavailable.
    public func plan(pressure: ResourcePressurePolicy.Decision, cpuRatio: Double?,
                     cpuSampledAtMonotonicNanoseconds: UInt64?,
                     atMonotonicTimeNanoseconds now: UInt64,
                     maximumSampleAgeNanoseconds: UInt64,
                     activePhysics: Int, physicsAdmissionBytes: UInt64,
                     streamingAdmissionBytes: UInt64) -> Plan? {
        guard cpuRatio.map({ $0.isFinite && $0 >= 0 && $0 <= 10 }) ?? true else { return nil }
        let currentPressure = pressure.rejectingStaleTelemetry(
            at: now, maximumAgeNanoseconds: maximumSampleAgeNanoseconds)
        let currentCPURatio: Double?
        let cpuSampleIsFresh: Bool
        if let cpuRatio, let cpuSampledAtMonotonicNanoseconds,
           now >= cpuSampledAtMonotonicNanoseconds {
            currentCPURatio = cpuRatio
            cpuSampleIsFresh = now - cpuSampledAtMonotonicNanoseconds <= maximumSampleAgeNanoseconds
        } else {
            currentCPURatio = nil
            cpuSampleIsFresh = false
        }
        return plan(pressure: currentPressure, cpuRatio: currentCPURatio,
                    cpuSampleIsFresh: cpuSampleIsFresh,
                    cpuSampledAtMonotonicNanoseconds: cpuSampledAtMonotonicNanoseconds,
                    maximumSampleAgeNanoseconds: maximumSampleAgeNanoseconds,
                    activePhysics: activePhysics, physicsAdmissionBytes: physicsAdmissionBytes,
                    streamingAdmissionBytes: streamingAdmissionBytes)
    }
}

extension OptionalWorkOrchestrator {
    /// One synchronized sample. Ratios use the caller's frozen per-resource budgets.
    /// Storage is independent of physics. Mandatory service stays outside this policy.
    public struct Coordinator: Sendable {
        public static let version = 1
        private let policy: OptionalWorkOrchestrator
        private var lastSample: UInt64?
        private var heldLoad: Double?
        private var healthySamples = 0
        private var renderHeld = false
        private var renderHealthySamples = 0
        private var renderGeneration: UInt64 = 0
        private var latestRenderOffer: RenderOffer?
        private var pendingRenderOffer: RenderOffer?
        private var pendingRenderStartedAt: UInt64?
        private var reservedRenderOverlap: UInt64 = 0
        private var pendingRenderInvalidated = false
        private var lastRenderTransitionAt: UInt64?

        public enum Bottleneck: Equatable, Sendable {
            case telemetryUnavailable, memory, thermal, gpu, cpu, storage, none
        }

        public enum RenderReason: Equatable, Sendable {
            case memory, thermal, gpu, manualPreference, recovery
        }

        /// A request to reserve overlap for an authored adjacent quality rank.
        /// The rank has meaning only within the calling renderer's profile list.
        public struct RenderOffer: Equatable, Sendable {
            public let fromRank: Int
            public let toRank: Int
            public let overlapBytes: UInt64
            public let reason: RenderReason
            fileprivate let issuedAt: UInt64
            fileprivate let generation: UInt64
            fileprivate let sampledAt: UInt64
            fileprivate let maximumAge: UInt64
        }

        public struct Decision: Sendable {
            public let plan: Plan
            public let bottleneck: Bottleneck
            public let renderOffer: RenderOffer?
            fileprivate let issuedAt: UInt64

            func streamingPressure(at now: UInt64) -> ResourcePressurePolicy.Decision {
                let pressure = plan.streamingPressureDecision(atMonotonicTimeNanoseconds: now)
                return now >= issuedAt ? pressure : pressure.deferringAllOptionalWorkForUnavailableTelemetry()
            }

            /// CPU headroom only. The scheduler owns slots and physics owns pool selection.
            public func allowsPhysicsWorkers(atMonotonicTimeNanoseconds now: UInt64) -> Bool {
                now >= issuedAt && bottleneck == .none && plan.allowsSimulationDetail(atMonotonicTimeNanoseconds: now)
            }
        }

        public init(policy: OptionalWorkOrchestrator) { self.policy = policy }

        /// Freeze one set per workload. All durations and timestamps are in nanoseconds.
        public struct TimingBudgets: Sendable {
            public let cpu, gpu, storage: UInt64

            public init?(cpu: UInt64, gpu: UInt64, storage: UInt64) {
                guard cpu > 0, gpu > 0, storage > 0 else { return nil }
                self.cpu = cpu
                self.gpu = gpu
                self.storage = storage
            }
        }

        /// Join observations collected within one monotonic window ending at now.
        /// Supply elapsed durations, never absolute device timestamps. Missing, zero or
        /// impossible durations withhold all optional grants. Use one coordinator per
        /// ordered stream. Leave at least one clock tick between successive windows.
        public mutating func evaluateMeasured(pressure: ResourcePressurePolicy.Decision,
            budgets: TimingBudgets, cpuNanoseconds: UInt64?, gpuNanoseconds: UInt64?,
            storageNanoseconds: UInt64?, thermalLimited: Bool?, startedAt: UInt64,
            now: UInt64, maximumAge: UInt64, activePhysics: Int, physicsBytes: UInt64,
            streamingBytes: UInt64, currentRank: Int, minimumRank: Int, preferredRank: Int,
            overlapBytes: UInt64, transitionCooldown: UInt64) -> Decision? {
            let span = now >= startedAt ? now - startedAt : 0
            func ratio(_ elapsed: UInt64?, _ budget: UInt64) -> Double? {
                guard let elapsed, elapsed > 0, elapsed <= span else { return nil }
                return min(10, Double(elapsed) / Double(budget))
            }
            let cpu = ratio(cpuNanoseconds, budgets.cpu)
            let gpu = ratio(gpuNanoseconds, budgets.gpu)
            let storage = ratio(storageNanoseconds, budgets.storage)
            let complete = pressure.sampledAtMonotonicNanoseconds >= startedAt &&
                pressure.status != .telemetryUnavailable && cpu != nil && gpu != nil && storage != nil
            let decision = evaluateDetailed(pressure: pressure, cpuRatio: cpu, gpuRatio: gpu,
                storageRatio: storage, thermalLimited: complete ? thermalLimited : nil,
                sampledAt: startedAt, now: now, maximumAge: maximumAge, activePhysics: activePhysics,
                physicsBytes: physicsBytes, streamingBytes: streamingBytes, currentRank: currentRank,
                minimumRank: minimumRank, preferredRank: preferredRank, overlapBytes: overlapBytes,
                transitionCooldown: transitionCooldown)
            // Grants expire from the oldest observation, but the next window must
            // start after the newest one even when this window lacked telemetry.
            if decision != nil { lastSample = max(lastSample ?? now, now) }
            return decision
        }

        /// Combines existing physics and streaming grants with a renderer recommendation.
        /// The renderer owns its authored profile mapping and memory reservation. Each rank
        /// must correspond to a supported profile, and the provided overlap is a conservative
        /// estimate of extra bytes needed while both generations coexist.
        /// During preparation keep reporting the current overlap requirement for the pending generation.
        public mutating func evaluateDetailed(pressure: ResourcePressurePolicy.Decision,
            cpuRatio: Double?, gpuRatio: Double?, storageRatio: Double?, thermalLimited: Bool?,
            sampledAt: UInt64, now: UInt64, maximumAge: UInt64, activePhysics: Int,
            physicsBytes: UInt64, streamingBytes: UInt64, currentRank: Int,
            minimumRank: Int, preferredRank: Int, overlapBytes: UInt64,
            transitionCooldown: UInt64) -> Decision? {
            guard (0...64).contains(minimumRank), (minimumRank...64).contains(currentRank),
                  (minimumRank...64).contains(preferredRank), overlapBytes > 0 else {
                latestRenderOffer = nil
                if pendingRenderOffer != nil { pendingRenderInvalidated = true }
                return nil
            }
            if let pending = pendingRenderOffer,
               overlapBytes > reservedRenderOverlap || currentRank != pending.fromRank || pending.toRank < minimumRank ||
                (pending.toRank > pending.fromRank && preferredRank < pending.toRank) {
                pendingRenderInvalidated = true
            }
            let fresh = sampledAt <= now && now - sampledAt <= maximumAge &&
                (lastSample.map { sampledAt > $0 } ?? true) &&
                pressure.isFresh(at: now, maximumAgeNanoseconds: maximumAge) &&
                pressure.status != .telemetryUnavailable &&
                cpuRatio != nil && gpuRatio != nil && storageRatio != nil && thermalLimited != nil
            // Detailed decisions coordinate every resource. Incomplete or
            // stale evidence may retain a previous reduction target, but must
            // not grant optional physics admission or resident simulation work.
            // Keep the simpler evaluate overload's independent storage behavior.
            guard let plan = evaluate(pressure: pressure, cpuRatio: cpuRatio, gpuRatio: gpuRatio,
                storageRatio: storageRatio, thermalLimited: fresh ? thermalLimited : (thermalLimited == true ? true : nil),
                sampledAt: sampledAt,
                now: now, maximumAge: maximumAge, activePhysics: activePhysics,
                physicsBytes: physicsBytes, streamingBytes: streamingBytes) else { return nil }
            let bottleneck: Bottleneck
            if !fresh { bottleneck = .telemetryUnavailable }
            else if pressure.priority != .normal { bottleneck = .memory }
            else if thermalLimited == true { bottleneck = .thermal }
            else if gpuRatio! >= policy.cpuWarningRatio { bottleneck = .gpu }
            else if cpuRatio! >= policy.cpuWarningRatio { bottleneck = .cpu }
            else if storageRatio! >= policy.cpuWarningRatio { bottleneck = .storage }
            else { bottleneck = .none }

            let renderPressure = bottleneck == .memory || bottleneck == .thermal || bottleneck == .gpu
            if renderPressure {
                renderHeld = true
                renderHealthySamples = 0
            } else if bottleneck == .none && renderHeld {
                renderHealthySamples += 1
                if renderHealthySamples >= 2 { renderHeld = false }
            } else if bottleneck != .none {
                renderHealthySamples = 0
            }
            // Any newer evaluation invalidates an unstarted offer, including one whose
            // telemetry disappeared or whose preference changed.
            renderGeneration &+= 1
            latestRenderOffer = nil
            let cooled = lastRenderTransitionAt.map { now >= $0 && now - $0 >= transitionCooldown } ?? true
            guard fresh, cooled, pendingRenderOffer == nil else {
                return Decision(plan: plan, bottleneck: bottleneck, renderOffer: nil, issuedAt: now)
            }
            let target: Int
            let reason: RenderReason
            if renderPressure && currentRank > minimumRank {
                target = currentRank - 1
                reason = bottleneck == .memory ? .memory : bottleneck == .thermal ? .thermal : .gpu
            } else if preferredRank < currentRank {
                target = currentRank - 1
                reason = .manualPreference
            } else if !renderHeld && bottleneck == .none && preferredRank > currentRank {
                target = currentRank + 1
                reason = .recovery
            } else {
                return Decision(plan: plan, bottleneck: bottleneck, renderOffer: nil, issuedAt: now)
            }
            let offer = RenderOffer(fromRank: currentRank, toRank: target, overlapBytes: overlapBytes,
                reason: reason, issuedAt: now, generation: renderGeneration,
                sampledAt: min(sampledAt, pressure.sampledAtMonotonicNanoseconds), maximumAge: maximumAge)
            latestRenderOffer = offer
            return Decision(plan: plan, bottleneck: bottleneck, renderOffer: offer, issuedAt: now)
        }

        /// Call only after the renderer has acquired its own overlap reservation. A stale,
        /// superseded, underfunded or concurrent offer is rejected without side effects.
        public mutating func beginRenderTransition(_ offer: RenderOffer, reservedOverlapBytes: UInt64,
                                                   at now: UInt64) -> Bool {
            guard pendingRenderOffer == nil, latestRenderOffer == offer,
                  reservedOverlapBytes >= offer.overlapBytes, now >= offer.issuedAt,
                  now - offer.sampledAt <= offer.maximumAge else { return false }
            pendingRenderOffer = offer
            pendingRenderStartedAt = now
            reservedRenderOverlap = reservedOverlapBytes
            pendingRenderInvalidated = false
            latestRenderOffer = nil
            return true
        }

        /// A pending upgrade can be invalidated by later pressure or missing telemetry.
        /// The renderer can use this check to cancel expensive preparation early.
        public func isRenderTransitionValid(_ offer: RenderOffer) -> Bool {
            pendingRenderOffer == offer && !pendingRenderInvalidated
        }

        /// The caller publishes the returned rank only after successful renderer creation.
        /// Failure returns nil, so the caller retains the previously active generation.
        public mutating func finishRenderTransition(_ offer: RenderOffer, succeeded: Bool, at now: UInt64) -> Int? {
            guard let pending = pendingRenderOffer, pending == offer,
                  let startedAt = pendingRenderStartedAt, now >= startedAt else { return nil }
            pendingRenderOffer = nil
            pendingRenderStartedAt = nil
            reservedRenderOverlap = 0
            lastRenderTransitionAt = now
            // Never publish a delayed upgrade using expired cost or memory evidence.
            let fresh = now - pending.sampledAt <= pending.maximumAge
            let permitted = succeeded && !pendingRenderInvalidated &&
                (pending.toRank < pending.fromRank || fresh)
            pendingRenderInvalidated = false
            return permitted ? pending.toRank : nil
        }

        /// Two distinct healthy samples are required to reopen shared admissions.
        /// Use the oldest measurement timestamp and revalidate grants at application.
        public mutating func evaluate(pressure: ResourcePressurePolicy.Decision,
            cpuRatio: Double?, gpuRatio: Double?, storageRatio: Double?, thermalLimited: Bool?,
            sampledAt: UInt64, now: UInt64, maximumAge: UInt64,
            activePhysics: Int, physicsBytes: UInt64, streamingBytes: UInt64) -> Plan? {
            // An untaken offer cannot outlive a new sample, including a plain evaluation.
            latestRenderOffer = nil
            if let pending = pendingRenderOffer, pending.toRank > pending.fromRank {
                let fresh = sampledAt <= now && now - sampledAt <= maximumAge &&
                    (lastSample.map { sampledAt > $0 } ?? true) &&
                    pressure.isFresh(at: now, maximumAgeNanoseconds: maximumAge) &&
                    pressure.status != .telemetryUnavailable
                if !fresh || pressure.priority != .normal || thermalLimited != false ||
                    cpuRatio.map({ !$0.isFinite || $0 < 0 || $0 >= policy.cpuWarningRatio }) != false ||
                    gpuRatio.map({ !$0.isFinite || $0 < 0 || $0 >= policy.cpuWarningRatio }) != false ||
                    storageRatio.map({ !$0.isFinite || $0 < 0 || $0 >= policy.cpuWarningRatio }) != false {
                    pendingRenderInvalidated = true
                }
            }
            guard (0...policy.maximumPhysicsBodies).contains(activePhysics),
                  [cpuRatio, gpuRatio, storageRatio].allSatisfy({
                      $0.map { $0.isFinite && (0...10).contains($0) } ?? true
                  }) else { return nil }
            var ratio: Double?
            if sampledAt <= now, now - sampledAt <= maximumAge,
               lastSample.map({ sampledAt > $0 }) ?? true,
               pressure.isFresh(at: now, maximumAgeNanoseconds: maximumAge),
               let cpuRatio, let gpuRatio, let thermalLimited {
                lastSample = sampledAt
                let load = max(cpuRatio, gpuRatio, thermalLimited ? policy.cpuCriticalRatio : 0)
                if load >= policy.cpuWarningRatio {
                    heldLoad = max(heldLoad ?? 0, load)
                    healthySamples = 0
                } else if heldLoad != nil {
                    healthySamples += 1
                    if healthySamples >= 2 { heldLoad = nil }
                }
                ratio = heldLoad ?? load
            } else {
                healthySamples = 0
                if let heldLoad {
                    return policy.plan(pressure: pressure.rejectingStaleTelemetry(
                        at: now, maximumAgeNanoseconds: maximumAge),
                        cpuRatio: heldLoad, cpuSampleIsFresh: false,
                        cpuSampledAtMonotonicNanoseconds: nil,
                        maximumSampleAgeNanoseconds: maximumAge,
                        activePhysics: activePhysics, physicsAdmissionBytes: physicsBytes,
                        streamingAdmissionBytes: 0)
                }
            }
            let canStream = storageRatio.map { $0 < policy.cpuWarningRatio } ?? false
            return policy.plan(pressure: pressure, cpuRatio: ratio,
                cpuSampledAtMonotonicNanoseconds: sampledAt,
                atMonotonicTimeNanoseconds: now, maximumSampleAgeNanoseconds: maximumAge,
                activePhysics: activePhysics, physicsAdmissionBytes: physicsBytes,
                streamingAdmissionBytes: canStream ? streamingBytes : 0)
        }
    }
}
