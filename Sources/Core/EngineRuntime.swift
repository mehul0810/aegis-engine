import Foundation

/// Configuration shared by one running engine session.
///
/// Each game selects its fixed-step policy and bound on resources registered with the session.
/// Fixed-step accumulators remain value-owned by their systems; the runtime gates advancement
/// against the session state. The resource count is an ownership bound, not a byte-level budget.
public struct EngineConfiguration: Equatable, Sendable {
    public static let maximumResourceLimit = 65_536
    public static let maximumStepsPerAdvance = 256

    public let fixedStepClock: FixedStepClock.Configuration
    public let maximumOwnedResources: Int

    public init?(fixedStepClock: FixedStepClock.Configuration = .default60Hz,
                 maximumOwnedResources: Int) {
        guard (1...Self.maximumResourceLimit).contains(maximumOwnedResources),
              fixedStepClock.maximumStepsPerAdvance <= Self.maximumStepsPerAdvance
        else { return nil }
        self.fixedStepClock = fixedStepClock
        self.maximumOwnedResources = maximumOwnedResources
    }

    /// Configuration for the bounded native street laboratory, not a game-wide default.
    public static let nativeLab = EngineConfiguration(maximumOwnedResources: 64)!
}

public enum EngineRuntimeState: String, Encodable, Equatable, Sendable {
    case created
    case starting
    case running
    case stopping
    case stopped
}

public enum EngineRuntimeOperation: String, Equatable, Sendable {
    case start
    case advanceClock
    case resetClock
    case retainResource
    case submitJob
}

public enum EngineRuntimeError: Error, Equatable, Sendable {
    case invalidState(operation: EngineRuntimeOperation, currentState: EngineRuntimeState)
    case clockConfigurationMismatch
    case ownedResourceLimitReached(limit: Int)
    case resourceIdentifierExhausted
    case jobSystemUnavailable
}

public struct EngineRuntimeShutdownReport: Equatable, Sendable {
    /// False while admitted work is retiring or a lifecycle hook is still running.
    public let completed: Bool
    public let releasedResourceCount: Int

    fileprivate init(completed: Bool, releasedResourceCount: Int) {
        self.completed = completed
        self.releasedResourceCount = releasedResourceCount
    }
}

public enum EngineRuntimeDrainResult: Equatable, Sendable {
    case drained
    case timedOut(runningJobCount: Int)
    case cancelled
    case tooManyWaiters(limit: Int)
}

/// A caller-classified fault requiring terminal session containment. Fixed
/// vocabulary deliberately excludes raw errors, paths, game identifiers,
/// device messages, stack traces and arbitrary text.
public struct EngineRuntimeFault: Encodable, Equatable, Sendable {
    public enum Domain: String, Encodable, Equatable, Sendable { case rendering, storage, memory, executor, host }
    public enum Cause: String, Encodable, Equatable, Sendable {
        case unavailable, capacityRefused, commandFailed, timeout, invariantViolation
    }

    public let domain: Domain
    public let cause: Cause

    public init(domain: Domain, cause: Cause) {
        self.domain = domain
        self.cause = cause
    }
}

/// Constant-size evidence of a runtime containment request and the currently
/// observed ownership boundary. It is not a crash dump or a diagnosis, and
/// registry removal does not prove device/third-party resource destruction.
public struct EngineRuntimeFaultReceipt: Encodable, Equatable, Sendable {
    public enum DrainOutcome: String, Encodable, Equatable, Sendable {
        case notObserved, drained, timedOut, cancelled, tooManyWaiters
    }

    public let schemaVersion: Int
    public let firstFault: EngineRuntimeFault
    public let stateAtFirstFault: EngineRuntimeState
    public let registeredResourcesAtFirstFault: Int
    public let state: EngineRuntimeState
    public let registeredResources: Int
    public let drainOutcome: DrainOutcome
    /// Running work at a timeout, or the waiter limit when admission refused.
    public let drainDetailCount: Int?
}

/// Owns one session's lifecycle, fixed-step policy, optional job executor, subsystem graph,
/// and registered strong references.
///
/// Clock accumulators remain value-owned by their systems, so copying a simulation copies its
/// timing state too. Runtime-gated clock updates, job submission, and the resource registry are
/// synchronized. Stop admission, drain jobs, then call synchronous `shutdown()` on the lifecycle
/// executor to stop subsystems and release resources. Keep the runtime alive through that sequence.
/// Create a new runtime to start another session.
public final class EngineRuntime: @unchecked Sendable {
    public let configuration: EngineConfiguration

    private let lock = NSLock()
    private let lifecycleLock = NSRecursiveLock()
    // Protected by lifecycleLock. Recursive entry from a stop hook must not release owners.
    private var stoppingSubsystems = false
    private let sessionGateLock = NSLock()
    private let subsystemRuntime: EngineSubsystemRuntime?
    private let ownedJobSystem: EngineJobSystem?
    private var runtimeState = EngineRuntimeState.created
    // Protected by lock. Startup hooks may register owners, their rollback destructors may not.
    private var disposingStartupResources = false
    private var nextResourceIdentifier: UInt64 = 1
    private var resources: [UInt64: AnyObject] = [:]
    // Protected by lock. Retain only the first terminal fault and latest
    // useful drain observation; no unbounded event log or error object.
    private struct Containment {
        let fault: EngineRuntimeFault
        let initialState: EngineRuntimeState
        let initialOwners: Int
        var drain: EngineRuntimeFaultReceipt.DrainOutcome = .notObserved
        var detail: Int? = nil
    }
    private var containment: Containment?


    public init(configuration: EngineConfiguration,
                jobSystemConfiguration: EngineJobSystemConfiguration? = nil) {
        self.configuration = configuration
        subsystemRuntime = nil
        ownedJobSystem = jobSystemConfiguration.map { EngineJobSystem(configuration: $0) }
    }

    /// Creates a session that owns a bounded dependency-ordered subsystem graph.
    ///
    /// Hooks run synchronously on the executor calling `start`, `stopAdmission`, or `shutdown`.
    /// A hook may retain resources while the runtime is `.starting`, but must not call lifecycle
    /// methods recursively. Jobs are admitted through the runtime only after startup succeeds.
    public init(configuration: EngineConfiguration, subsystems: [EngineSubsystem],
                jobSystemConfiguration: EngineJobSystemConfiguration? = nil) throws {
        self.configuration = configuration
        subsystemRuntime = subsystems.isEmpty ? nil : try EngineSubsystemRuntime(subsystems)
        ownedJobSystem = jobSystemConfiguration.map { EngineJobSystem(configuration: $0) }
    }

    public var state: EngineRuntimeState {
        synchronized { runtimeState }
    }

    public var ownedResourceCount: Int {
        synchronized { resources.count }
    }

    public var jobMetrics: EngineJobSystemMetrics? { ownedJobSystem?.metrics }

    /// Read a consistent snapshot without acquiring the scheduler's lock.
    /// The first reason remains stable across repeated containment requests.
    public var faultReceipt: EngineRuntimeFaultReceipt? {
        synchronized {
            containment.map {
                EngineRuntimeFaultReceipt(schemaVersion: 1, firstFault: $0.fault,
                    stateAtFirstFault: $0.initialState, registeredResourcesAtFirstFault: $0.initialOwners,
                    state: runtimeState, registeredResources: resources.count,
                    drainOutcome: $0.drain, drainDetailCount: $0.detail)
            }
        }
    }

    /// Close the existing job, clock and resource admission gates for a fatal
    /// caller-observed runtime fault. This does not drain jobs, stop subsystems
    /// or release registered owners. Continue with shutdownAndDrain and
    /// shutdown on the existing lifecycle executor; recovery requires a new
    /// session. A nil result means no runtime containment was admitted.
    /// Startup failures retain their existing rollback/retry contract instead.
    @discardableResult
    public func containFault(_ fault: EngineRuntimeFault) -> EngineRuntimeFaultReceipt? {
        _ = closeAdmission(recording: fault)
        return faultReceipt
    }


    public func start() throws {
        var discarded: [UInt64: AnyObject] = [:]
        let failure: (any Error)? = try lifecycleLock.withLock {
            try synchronized {
                guard runtimeState == .created else {
                    throw EngineRuntimeError.invalidState(operation: .start, currentState: runtimeState)
                }
                runtimeState = .starting
            }
            do {
                try subsystemRuntime?.start()
            } catch {
                synchronized {
                    disposingStartupResources = true
                    swap(&resources, &discarded)
                }
                return error
            }
            synchronized { runtimeState = .running }
            return nil
        }
        if let failure {
            // A destructor can reenter or wait for another executor. Keep the session
            // non-retryable until all runtime-owned references have been dropped.
            discarded.removeAll()
            synchronized {
                disposingStartupResources = false
                runtimeState = .created
            }
            throw failure
        }
    }

    /// Advances a value-owned clock using this session's fixed-step policy.
    public func advance(clock: inout FixedStepClock, elapsedSeconds: Double) throws -> FixedStepClock.Advance {
        try synchronized {
            guard runtimeState == .running else {
                throw EngineRuntimeError.invalidState(operation: .advanceClock, currentState: runtimeState)
            }
            guard clock.configuration == configuration.fixedStepClock else {
                throw EngineRuntimeError.clockConfigurationMismatch
            }
            return clock.advance(elapsedSeconds: elapsedSeconds)
        }
    }

    /// Clears a value-owned clock's fractional time while the session is running.
    public func resetClock(_ clock: inout FixedStepClock) throws {
        try synchronized {
            guard runtimeState == .running else {
                throw EngineRuntimeError.invalidState(operation: .resetClock, currentState: runtimeState)
            }
            guard clock.configuration == configuration.fixedStepClock else {
                throw EngineRuntimeError.clockConfigurationMismatch
            }
            clock.reset()
        }
    }

    /// Admits work only while the session is running. The retirement capture keeps the runtime's
    /// owners alive until executor bookkeeping and the operation have both finished.
    /// This source-compatible overload reserves the scheduler's documented default working-set estimate.
    public func submitJob<Output: Sendable>(
        qos: EngineJobQoS = .utility,
        dependencies: [EngineJobDependency] = [],
        operation: @escaping @Sendable () async throws -> Output
    ) throws -> EngineJobHandle<Output> {
        let estimate = ownedJobSystem?.defaultEstimatedMemoryBytes
            ?? EngineJobSystemConfiguration.defaultJobMemoryEstimateBytes
        return try submitJob(qos: qos, dependencies: dependencies,
                             estimatedMemoryBytes: estimate, operation: operation)
    }

    /// Admits work only while the session is running. The retirement capture keeps the runtime's
    /// owners alive until executor bookkeeping and the operation have both finished.
    public func submitJob<Output: Sendable>(
        qos: EngineJobQoS = .utility,
        dependencies: [EngineJobDependency] = [],
        estimatedMemoryBytes: Int,
        operation: @escaping @Sendable () async throws -> Output
    ) throws -> EngineJobHandle<Output> {
        try submitJob(qos: qos, dependencies: dependencies,
                      estimatedMemoryBytes: estimatedMemoryBytes, operation: operation,
                      onCompletion: { _ in })
    }

    /// Submit one authoritative tick. The synchronous operation must pass the
    /// granted ceiling to the solver and join any helper work before returning.
    /// A zero grant still runs the tick serially. Supply the coordinator's clock.
    /// Wait for the committed result before submitting another tick for this world.
    public func submitPhysicsStep<Output: Sendable>(
        decision: OptionalWorkOrchestrator.Coordinator.Decision,
        maximumWorkers: Int, estimatedMemoryBytes: Int,
        now: @escaping @Sendable () -> UInt64,
        step: @escaping @Sendable (Int) throws -> Output
    ) throws -> EngineJobHandle<Output> {
        guard let scheduler = ownedJobSystem else { throw EngineRuntimeError.jobSystemUnavailable }
        return try submitJob(qos: .userInitiated, estimatedMemoryBytes: estimatedMemoryBytes,
                             publishes: true, operation: {
            // Measure freshness at execution, never while queued or under the scheduler lock.
            let allowed = decision.allowsPhysicsWorkers(atMonotonicTimeNanoseconds: now())
            return try scheduler.withPhysicsSlots(maximum: allowed ? maximumWorkers : 0, step: step)
        }, onCompletion: { _ in })
    }

    /// Use the runtime admission and retirement gates for atomic publication.
    package func submitPublication(estimatedMemoryBytes: Int,
        operation: @escaping @Sendable () throws -> Void) throws -> EngineJobHandle<Void> {
        try submitJob(estimatedMemoryBytes: estimatedMemoryBytes, publishes: true,
                      operation: { try operation() }, onCompletion: { _ in })
    }

    /// Internal consumers may attach async completion work to the job's retirement boundary.
    /// Runtime drain includes this callback before the job is considered retired.
    func submitJob<Output: Sendable>(
        qos: EngineJobQoS = .utility,
        dependencies: [EngineJobDependency] = [],
        estimatedMemoryBytes: Int,
        publishes: Bool = false,
        operation: @escaping @Sendable () async throws -> Output,
        onCompletion: @escaping @Sendable (Result<Output, any Error>) async -> Void,
        didRetire: @escaping @Sendable (Result<Output, any Error>) async -> Void = { _ in }
    ) throws -> EngineJobHandle<Output> {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }

        guard synchronized({ runtimeState == .running }) else {
            throw EngineRuntimeError.invalidState(operation: .submitJob, currentState: state)
        }
        guard let ownedJobSystem else { throw EngineRuntimeError.jobSystemUnavailable }
        return try ownedJobSystem.submit(qos: qos, dependencies: dependencies,
                                         estimatedMemoryBytes: estimatedMemoryBytes,
                                         publishes: publishes, operation: operation, onCompletion: onCompletion,
                                         didRetire: { [self] result in
            _ = self.configuration
            await didRetire(result)
        })
    }

    /// Runs a small synchronous publication or mutation only while this session is running.
    /// The non-reentrant session gate remains held for the operation. It must not suspend, invoke
    /// caller code, submit jobs, or call lifecycle methods.
    @discardableResult
    func withRunningSession(_ operation: () throws -> Void) rethrows -> Bool {
        sessionGateLock.lock()
        defer { sessionGateLock.unlock() }
        guard synchronized({ runtimeState == .running }) else { return false }
        try operation()
        return true
    }

    /// Registers a resource that remains strongly owned until its handle or the runtime releases it.
    public func retainResource<Resource: AnyObject>(_ resource: Resource) throws -> EngineResourceHandle<Resource> {
        let identifier = try synchronized { () throws -> UInt64 in
            guard !disposingStartupResources, runtimeState == .starting || runtimeState == .running else {
                throw EngineRuntimeError.invalidState(operation: .retainResource, currentState: runtimeState)
            }
            guard resources.count < configuration.maximumOwnedResources else {
                throw EngineRuntimeError.ownedResourceLimitReached(limit: configuration.maximumOwnedResources)
            }
            guard nextResourceIdentifier < UInt64.max else {
                throw EngineRuntimeError.resourceIdentifierExhausted
            }
            let identifier = nextResourceIdentifier
            nextResourceIdentifier += 1
            resources[identifier] = resource
            return identifier
        }
        return EngineResourceHandle(runtime: self, identifier: identifier)
    }

    /// Stops admission and releases owners when no jobs remain active. If a job ignores
    /// cancellation, this compatibility API leaves the runtime `.stopping` and releases nothing.
    /// Drain asynchronously, then call this method again on the lifecycle executor.
    @discardableResult
    public func shutdown() -> EngineRuntimeShutdownReport {
        guard closeAdmission() else {
            return EngineRuntimeShutdownReport(completed: false, releasedResourceCount: 0)
        }
        let releasedResources: [AnyObject] = {
            lifecycleLock.lock()
            defer { lifecycleLock.unlock() }

            guard !stoppingSubsystems, synchronized({ runtimeState == .stopping }),
                  ownedJobSystem?.isRetired ?? true else { return [] }
            stoppingSubsystems = true
            defer { stoppingSubsystems = false }
            subsystemRuntime?.shutdown()
            return synchronized {
                let values = Array(resources.values)
                resources.removeAll(keepingCapacity: false)
                runtimeState = .stopped
                // Both the synchronous stop hooks and the existing retirement
                // guard completed. Record evidence, not physical destruction.
                containment?.drain = .drained
                containment?.detail = nil
                return values
            }
        }()
        // Resource deinitializers may call runtime APIs. Drop owners outside lifecycleLock.
        return EngineRuntimeShutdownReport(completed: state == .stopped,
                                           releasedResourceCount: releasedResources.count)
    }

    /// Stops all new work and waits up to `timeout` seconds for jobs to retire. This async method
    /// never runs synchronous subsystem hooks. After `.drained`, call `shutdown()` on the lifecycle
    /// executor to release resources. A timeout is diagnostic only and leaves owners intact.
    /// During startup rollback a drain returns `.cancelled` without closing the retryable executor.
    public func shutdownAndDrain(timeout: TimeInterval) async -> EngineRuntimeDrainResult {
        guard closeAdmission() else { return .cancelled }
        let result: EngineRuntimeDrainResult
        if let ownedJobSystem {
            switch await ownedJobSystem.drain(timeout: timeout) {
            case .drained: result = .drained
            case let .timedOut(runningJobCount): result = .timedOut(runningJobCount: runningJobCount)
            case .cancelled: result = .cancelled
            case let .tooManyWaiters(limit): result = .tooManyWaiters(limit: limit)
            }
        } else {
            result = .drained
        }
        recordFaultDrain(result)
        return result
    }

    private func recordFaultDrain(_ result: EngineRuntimeDrainResult) {
        synchronized {
            // A late waiter cannot downgrade a successfully drained session.
            guard containment != nil, containment?.drain != .drained else { return }
            switch result {
            case .drained:
                containment?.drain = .drained; containment?.detail = nil
            case let .timedOut(count):
                containment?.drain = .timedOut; containment?.detail = count
            case .cancelled:
                containment?.drain = .cancelled; containment?.detail = nil
            case let .tooManyWaiters(limit):
                containment?.drain = .tooManyWaiters; containment?.detail = limit
            }
        }
    }

    /// Closes job admission and gates clock/resource access without releasing owners. A native
    /// host closes frame admission first, waits for GPU retirement, then drains jobs and shuts down.
    public func stopAdmission() {
        _ = closeAdmission()
    }

    /// Close admission before returning to a native completion callback. Caller
    /// cancellation handlers run separately and remain part of the drain.
    package func containFaultFromCompletion(_ fault: EngineRuntimeFault) {
        _ = closeAdmission(recording: fault, deferringCancellation: true)
    }

    private func closeAdmission(recording fault: EngineRuntimeFault? = nil,
                                deferringCancellation: Bool = false) -> Bool {
        lifecycleLock.lock()
        sessionGateLock.lock()
        let phase = synchronized { () -> EngineRuntimeState in
            if let fault {
                guard runtimeState == .running || runtimeState == .stopping else { return runtimeState }
                if containment == nil {
                    containment = Containment(fault: fault, initialState: runtimeState,
                                              initialOwners: resources.count)
                }
            }
            // Publish the reason and gate state in one critical section.
            if runtimeState != .stopped && runtimeState != .starting { runtimeState = .stopping }
            return runtimeState
        }
        sessionGateLock.unlock()
        lifecycleLock.unlock()
        // The state gates submissions now. Cancel only after unlocking the lifecycle;
        // concurrent stop calls can safely help close the scheduler's idempotent gate.
        if phase == .stopping { ownedJobSystem?.stopAdmission(deferringCancellation: deferringCancellation) }
        return phase != .starting
    }

    fileprivate func resource(for identifier: UInt64) -> AnyObject? {
        synchronized { resources[identifier] }
    }

    fileprivate func releaseResource(_ identifier: UInt64) {
        let releasedResource: AnyObject? = synchronized {
            guard runtimeState != .stopping else { return nil }
            return resources.removeValue(forKey: identifier)
        }
        withExtendedLifetime(releasedResource) {}
    }

    deinit {
        // A runtime configured with an owned executor must be explicitly stopped and drained by
        // its lifecycle owner so synchronous hooks remain on the caller's lifecycle executor.
        guard ownedJobSystem == nil else { return }
        _ = shutdown()
    }

    private func synchronized<Value>(_ operation: () throws -> Value) rethrows -> Value {
        lock.lock()
        defer { lock.unlock() }
        return try operation()
    }
}

/// A weak lookup into the runtime's bounded resource registry.
///
/// The handle does not keep the runtime alive. Releasing it removes the runtime's strong
/// reference; reading `resource` after release or shutdown returns `nil`.
public final class EngineResourceHandle<Resource: AnyObject> {
    private weak var runtime: EngineRuntime?
    private let identifier: UInt64

    fileprivate init(runtime: EngineRuntime, identifier: UInt64) {
        self.runtime = runtime
        self.identifier = identifier
    }

    public var resource: Resource? {
        runtime?.resource(for: identifier) as? Resource
    }

    public func release() {
        runtime?.releaseResource(identifier)
        runtime = nil
    }

    deinit {
        release()
    }
}
