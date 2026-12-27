import AegisCore
import AegisMetal
import Metal
import Dispatch
import Foundation

/// Opt-in macOS pressure input for one budget and one serial policy consumer.
/// Sample on a control path. Until the first event, system pressure is unknown.
/// Use the device initializer for fresh process and Metal readings on every sample.
public final class NativeResourcePressureMonitor: @unchecked Sendable {
    func usesBudget(_ candidate: ResourceResidencyBudget) -> Bool { budget === candidate }
    public struct Observation: Sendable {
        public let residency: ResourceResidencyBudgetSnapshot
        public let decision: ResourcePressurePolicy.Decision
        public let monotonicTimeNanoseconds: UInt64
        /// Strongest delivered level since the previous sample, or the sticky
        /// level. Nil until a signal arrives. Use the counts to identify repeats.
        public let sampledSystemPressure: ResourcePressurePolicy.SystemPressure?
        /// Most recent delivered level, which can differ from a transient peak.
        public let latestSystemPressure: ResourcePressurePolicy.SystemPressure?
        public let deliveries: Deliveries
    }

    /// Counts accepted callbacks, not underlying operating system events.
    /// A coalesced mask counts once at its strongest level.
    public struct Deliveries: Equatable, Sendable {
        public private(set) var normal: UInt64 = 0
        public private(set) var warning: UInt64 = 0
        public private(set) var critical: UInt64 = 0

        fileprivate mutating func record(_ level: ResourcePressurePolicy.SystemPressure) {
            switch level {
            case .normal: if normal < .max { normal += 1 }
            case .warning: if warning < .max { warning += 1 }
            case .critical: if critical < .max { critical += 1 }
            }
        }
    }

    typealias Reader = @Sendable () -> (process: UInt64?, metal: UInt64?)
    private let read: Reader?
    private typealias Level = ResourcePressurePolicy.SystemPressure
    private let budget: ResourceResidencyBudget
    private let source: (any DispatchSourceMemoryPressure)?
    // The lock serializes samples, event delivery and shutdown. The source is
    // immutable after initialization and its callback never owns the monitor.
    private let lock = NSLock()
    private var policy: ResourcePressurePolicy
    private var deliveries = Deliveries()
    private var latest: Level?
    private var peak: Level?
    private var stopped = false

    public convenience init?(budget: ResourceResidencyBudget, configuration: ResourcePressurePolicy.Configuration) {
        guard configuration.observesSystemPressure, configuration.budgetLimits == budget.limits else { return nil }
        self.init(budget: budget, policy: .init(configuration: configuration), source: Self.makeSource())
    }

    /// The caller explicitly chooses whether to require a Dispatch event as well.
    /// When disabled, at least one measured threshold must drive the policy.
    public convenience init?(budget: ResourceResidencyBudget, configuration: ResourcePressurePolicy.Configuration,
                             device: any MTLDevice) {
        guard configuration.budgetLimits == budget.limits,
              configuration.processFootprintThresholds != nil || configuration.metalAllocationThresholds != nil
        else { return nil }
        self.init(budget: budget, policy: .init(configuration: configuration),
                  source: configuration.observesSystemPressure ? Self.makeSource() : nil) {
            let sample = MetalMemorySample(device: device)
            return (sample.processPhysicalFootprintBytes, UInt64(exactly: sample.metalAllocatedBytes))
        }
    }

    private static func makeSource() -> any DispatchSourceMemoryPressure {
        DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical],
                                                queue: .global(qos: .utility))
    }

    init(budget: ResourceResidencyBudget, policy: ResourcePressurePolicy,
         source: (any DispatchSourceMemoryPressure)?, read: Reader? = nil) {
        self.read = read
        self.budget = budget
        self.policy = policy
        self.source = source
        source?.setEventHandler { [weak self] in
            guard let self, let source = self.source else { return }
            self.record(source.data)
        }
        source?.activate()
    }

    deinit { stop() }

    /// Stop permanently. A late callback cannot reopen a stopped monitor.
    public func stop() {
        let cancel = lock.withLock {
            guard !stopped else { return false }
            stopped = true
            return true
        }
        if cancel { source?.cancel() }
    }

    func record(_ event: DispatchSource.MemoryPressureEvent) {
        let level: Level
        if event.contains(.critical) { level = .critical }
        else if event.contains(.warning) { level = .warning }
        else if event == .normal { level = .normal }
        else { return }
        lock.withLock {
            guard !stopped else { return }
            deliveries.record(level)
            latest = level
            if level.rawValue > (peak?.rawValue ?? -1) { peak = level }
        }
    }

    /// Observe the strongest event since the last sample once, then track the
    /// latest level until another event arrives. Returns nil after shutdown.
    public func sample() -> ResourcePressurePolicy.Decision? {
        observe()?.decision
    }

    /// Use the exact ledger snapshot that drove the decision for diagnostic traces.
    public func observe() -> Observation? {
        observe(at: nil)
    }

    func sample(at time: UInt64) -> ResourcePressurePolicy.Decision? {
        observe(at: time)?.decision
    }

    func observe(at time: UInt64?) -> Observation? {
        lock.withLock {
            guard !stopped else { return nil }
            let residency: ResourceResidencyBudgetSnapshot
            if let reading = read?() {
                residency = budget.snapshot(processBytes: reading.process, metalBytes: reading.metal)
            } else {
                residency = budget.snapshot
            }
            let now = time ?? DispatchTime.now().uptimeNanoseconds
            let level = peak ?? latest
            peak = nil
            let decision = policy.evaluate(.init(residency: residency, systemPressure: level,
                                                 monotonicTimeNanoseconds: now))
            return Observation(residency: residency, decision: decision, monotonicTimeNanoseconds: now,
                               sampledSystemPressure: level, latestSystemPressure: latest, deliveries: deliveries)
        }
    }
}
