import AegisCore
import Dispatch
import Foundation

/// Opt-in macOS pressure input for one budget and one serial policy consumer.
/// Sample on a control path. Until the first event, system pressure is unknown.
/// The owner supplies any configured process and Metal measurements to the ledger.
public final class NativeResourcePressureMonitor: @unchecked Sendable {
    private typealias Level = ResourcePressurePolicy.SystemPressure
    private let budget: ResourceResidencyBudget
    private let source: (any DispatchSourceMemoryPressure)?
    // The lock serializes samples, event delivery and shutdown. The source is
    // immutable after initialization and its callback never owns the monitor.
    private let lock = NSLock()
    private var policy: ResourcePressurePolicy
    private var latest: Level?
    private var peak: Level?
    private var stopped = false

    public convenience init?(budget: ResourceResidencyBudget, configuration: ResourcePressurePolicy.Configuration) {
        guard configuration.observesSystemPressure, configuration.budgetLimits == budget.limits else { return nil }
        self.init(budget: budget, policy: .init(configuration: configuration),
                  source: DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical],
                                                                   queue: .global(qos: .utility)))
    }

    init(budget: ResourceResidencyBudget, policy: ResourcePressurePolicy, source: (any DispatchSourceMemoryPressure)?) {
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
            latest = level
            if level.rawValue > (peak?.rawValue ?? -1) { peak = level }
        }
    }

    /// Observe the strongest event since the last sample once, then track the
    /// latest level until another event arrives. Returns nil after shutdown.
    public func sample() -> ResourcePressurePolicy.Decision? {
        sample(at: DispatchTime.now().uptimeNanoseconds)
    }

    func sample(at time: UInt64) -> ResourcePressurePolicy.Decision? {
        lock.withLock {
            guard !stopped else { return nil }
            let level = peak ?? latest
            peak = nil
            return policy.evaluate(.init(residency: budget.snapshot, systemPressure: level,
                                         monotonicTimeNanoseconds: time))
        }
    }
}
