import Foundation

public enum EngineJobDrainResult: Equatable, Sendable {
    case drained
    case timedOut(runningJobCount: Int)
    case cancelled
    case tooManyWaiters(limit: Int)
}

public enum EngineJobQoS: Sendable, Equatable {
    case background
    case utility
    case userInitiated

    fileprivate var taskPriority: TaskPriority {
        switch self {
        case .background: .background
        case .utility: .utility
        case .userInitiated: .userInitiated
        }
    }
}

public struct EngineJobSystemConfiguration: Sendable, Equatable {
    public static let maximumWorkerCountLimit = 64
    public static let maximumPendingQueueLimit = 65_536
    public static let maximumDependenciesPerJob = 64
    public static let maximumOutstandingMemoryLimit = 4 * 1_024 * 1_024 * 1_024
    public static let defaultJobMemoryEstimateBytes = 16 * 1_024 * 1_024

    public let maximumConcurrentJobs: Int
    public let maximumQueuedJobs: Int
    /// Caller-estimated working-set budget for queued and running operations combined.
    public let maximumOutstandingMemoryBytes: Int
    /// Slots reserved for user-initiated queued work. Running work and memory
    /// remain subject to the same limits as all other requests.
    public let reservedUserInitiatedQueueSlots: Int
    /// Choose higher QoS ready jobs first, with one oldest-ready dispatch in four.
    public var prioritizesQoS = false
    /// Enable before constructing the scheduler to time dispatched operations.
    public var measuresExecutionTime = false

    public init?(maximumConcurrentJobs: Int, maximumQueuedJobs: Int,
                 maximumOutstandingMemoryBytes: Int = 256 * 1_024 * 1_024,
                 reservedUserInitiatedQueueSlots: Int = 0,
                 activeProcessorCount: Int = ProcessInfo.processInfo.activeProcessorCount) {
        guard activeProcessorCount > 0,
              (1...min(Self.maximumWorkerCountLimit, activeProcessorCount)).contains(maximumConcurrentJobs),
              (1...Self.maximumPendingQueueLimit).contains(maximumQueuedJobs),
              (0..<maximumQueuedJobs).contains(reservedUserInitiatedQueueSlots),
              (1...Self.maximumOutstandingMemoryLimit).contains(maximumOutstandingMemoryBytes) else { return nil }
        self.maximumConcurrentJobs = maximumConcurrentJobs
        self.maximumQueuedJobs = maximumQueuedJobs
        self.maximumOutstandingMemoryBytes = maximumOutstandingMemoryBytes
        self.reservedUserInitiatedQueueSlots = reservedUserInitiatedQueueSlots
    }

    /// Uses a conservative worker count and caller-owned queue and memory bounds.
    public static func recommended(maximumConcurrentJobs: Int? = nil,
                                   maximumQueuedJobs: Int,
                                   maximumOutstandingMemoryBytes: Int = 256 * 1_024 * 1_024) -> EngineJobSystemConfiguration? {
        let processors = ProcessInfo.processInfo.activeProcessorCount
        let requested = maximumConcurrentJobs ?? min(processors, 4)
        return EngineJobSystemConfiguration(maximumConcurrentJobs: min(requested, min(processors, Self.maximumWorkerCountLimit)),
                                            maximumQueuedJobs: maximumQueuedJobs,
                                            maximumOutstandingMemoryBytes: maximumOutstandingMemoryBytes,
                                            activeProcessorCount: processors)
    }
}

public enum EngineJobSystemError: Error, Equatable, Sendable {
    case queueFull(limit: Int)
    case alreadyShutDown
    case identifierExhausted
    case tooManyDependencies(limit: Int)
    case tooManyWaiters(limit: Int)
    case foreignDependency
    case dependencyFailed(jobIdentifier: UInt64)
    case resultTypeMismatch
    case invalidMemoryEstimate
    case memoryBudgetFull(limit: Int)
}

public struct EngineJobSystemMetrics: Equatable, Sendable {
    public let queuedJobCount: Int
    public let runningJobCount: Int
    public let submittedCount: UInt64
    public let succeededCount: UInt64
    public let failedCount: UInt64
    public let cancelledCount: UInt64
    public let rejectedCount: UInt64
    public let peakQueueDepth: Int
    public let cumulativeQueueWaitNanoseconds: UInt64
    public let maximumQueueWaitNanoseconds: UInt64
    /// Zero unless execution timing is enabled. Counts dispatched operations with a recorded outcome. Jobs canceled or failed
    /// while still queued are excluded. Running jobs are included only after completion.
    public let measuredExecutionCount: UInt64
    /// Elapsed wall time from task entry through operation completion, including async
    /// suspension and cancellation checks. Queue wait and completion callbacks are excluded.
    /// Counts and durations saturate at UInt64.max and do not measure CPU time.
    public let cumulativeExecutionNanoseconds: UInt64
    public let maximumExecutionNanoseconds: UInt64
    public let reservedMemoryBytes: Int
    public let peakReservedMemoryBytes: Int
}

public struct EngineJobDependency: Sendable {
    public let identifier: UInt64
    fileprivate let systemIdentifier: UUID
    fileprivate let completion: EngineJobPromise<Void>

    fileprivate init(identifier: UInt64, systemIdentifier: UUID, completion: EngineJobPromise<Void>) {
        self.identifier = identifier
        self.systemIdentifier = systemIdentifier
        self.completion = completion
    }
}

public struct EngineJobHandle<Output: Sendable>: Sendable {
    public let identifier: UInt64
    private let systemIdentifier: UUID
    private let result: EngineJobPromise<Output>
    private let completion: EngineJobPromise<Void>
    private let cancelOperation: @Sendable (UInt64) -> Void

    fileprivate init(identifier: UInt64, systemIdentifier: UUID, result: EngineJobPromise<Output>,
                     completion: EngineJobPromise<Void>,
                     cancel: @escaping @Sendable (UInt64) -> Void) {
        self.identifier = identifier
        self.systemIdentifier = systemIdentifier
        self.result = result
        self.completion = completion
        cancelOperation = cancel
    }

    public var dependency: EngineJobDependency {
        EngineJobDependency(identifier: identifier, systemIdentifier: systemIdentifier,
                            completion: completion)
    }

    /// Waits for this job's result. Canceling the waiting task does not cancel the job.
    public func value() async throws -> Output {
        try await result.value()
    }

    /// Nonblocking snapshot. Nil until the job terminates, even if a waiter cancelled.
    public var outcome: Result<Output, any Error>? { result.outcome }

    /// Requests cancellation. Running work must cooperate; queued work is removed immediately.
    public func cancel() {
        cancelOperation(identifier)
    }
}

package protocol EnginePublicationScheduler: Sendable {
    func submitPublication(estimatedMemoryBytes: Int,
        operation: @escaping @Sendable () throws -> Void) throws -> EngineJobHandle<Void>
}

extension EngineRuntime: EnginePublicationScheduler {}

/// A bounded asynchronous executor. Queue limits cover pending work, active work is bounded by
/// worker count, and caller-estimated operation memory is reserved across queued and active work.
/// The estimate must include closure captures and temporary working memory; completed output
/// ownership transfers to the returned handle and is outside the scheduler reservation.
/// Dependencies must refer to existing jobs. Completed jobs are retained only by their handles.
public final class EngineJobSystem: EnginePublicationScheduler, @unchecked Sendable {
    static let maximumDrainWaiters = EngineRetirementSignal.maximumWaiters
    private struct Job {
        let identifier: UInt64
        let dependencies: [EngineJobDependency]
        let estimatedMemoryBytes: Int
        let enqueuedAt: ContinuousClock.Instant
        let qos: EngineJobQoS
        let publishes: Bool
        let operation: @Sendable () async throws -> any Sendable
        let resolve: @Sendable (Result<any Sendable, any Error>) -> Void
        let onCompletion: @Sendable (Result<any Sendable, any Error>) async -> Void
        let didRetire: @Sendable (Result<any Sendable, any Error>) async -> Void
    }

    private let lock = NSLock()
    private let clock = ContinuousClock()
    private let runningCompletionGroup = DispatchGroup()
    private let retirementSignal = EngineRetirementSignal()
    private let systemIdentifier = UUID()
    private let configuration: EngineJobSystemConfiguration
    private var nextIdentifier: UInt64 = 1
    private var queue: [UInt64: Job] = [:]
    private var dependents: [UInt64: Set<UInt64>] = [:]
    private var ready = ReadyJobs()
    private var running: [UInt64: Task<Void, Never>] = [:]
    private var borrowedPhysicsSlots = 0
    private var runningMemory: [UInt64: Int] = [:]
    private var isShutDown = false
    private var shutdownWaitTask: Task<Void, Never>?
    private var completionNotificationRegistrationCount = 0
    private var submittedCount: UInt64 = 0
    private var succeededCount: UInt64 = 0
    private var failedCount: UInt64 = 0
    private var cancelledCount: UInt64 = 0
    private var rejectedCount: UInt64 = 0
    private var peakQueueDepth = 0
    private var cumulativeQueueWaitNanoseconds: UInt64 = 0
    private var maximumQueueWaitNanoseconds: UInt64 = 0
    private var measuredExecutionCount: UInt64 = 0
    private var cumulativeExecutionNanoseconds: UInt64 = 0
    private var maximumExecutionNanoseconds: UInt64 = 0
    private var reservedMemoryBytes = 0
    private var peakReservedMemoryBytes = 0

    public init(configuration: EngineJobSystemConfiguration) {
        self.configuration = configuration
    }

    public var metrics: EngineJobSystemMetrics {
        synchronized {
            EngineJobSystemMetrics(queuedJobCount: queue.count, runningJobCount: running.count,
                                  submittedCount: submittedCount, succeededCount: succeededCount,
                                  failedCount: failedCount, cancelledCount: cancelledCount,
                                  rejectedCount: rejectedCount, peakQueueDepth: peakQueueDepth,
                                  cumulativeQueueWaitNanoseconds: cumulativeQueueWaitNanoseconds,
                                  maximumQueueWaitNanoseconds: maximumQueueWaitNanoseconds,
                                  measuredExecutionCount: measuredExecutionCount,
                                  cumulativeExecutionNanoseconds: cumulativeExecutionNanoseconds,
                                  maximumExecutionNanoseconds: maximumExecutionNanoseconds,
                                  reservedMemoryBytes: reservedMemoryBytes,
                                  peakReservedMemoryBytes: peakReservedMemoryBytes)
        }
    }

    var defaultEstimatedMemoryBytes: Int {
        min(EngineJobSystemConfiguration.defaultJobMemoryEstimateBytes,
            configuration.maximumOutstandingMemoryBytes)
    }

    /// Admits a job or fails immediately when the queue or declared memory budget is full.
    /// By default ready jobs preserve submission order; jobs with unresolved dependencies yield to later
    /// independent work. A failed dependency prevents the dependent operation from running.
    /// Source-compatible entry point using the documented default working-set estimate.
    /// Pass an explicit estimate for larger or unusually memory-intensive operations. The fallback
    /// is capped by the configured total; budgets below 16 MiB therefore serialize legacy jobs.
    public func submit<Output: Sendable>(
        qos: EngineJobQoS = .utility,
        dependencies: [EngineJobDependency] = [],
        operation: @escaping @Sendable () async throws -> Output
    ) throws -> EngineJobHandle<Output> {
        return try submit(qos: qos, dependencies: dependencies,
                          estimatedMemoryBytes: defaultEstimatedMemoryBytes, operation: operation)
    }

    public func submit<Output: Sendable>(
        qos: EngineJobQoS = .utility,
        dependencies: [EngineJobDependency] = [],
        estimatedMemoryBytes: Int,
        operation: @escaping @Sendable () async throws -> Output
    ) throws -> EngineJobHandle<Output> {
        try submit(qos: qos, dependencies: dependencies, estimatedMemoryBytes: estimatedMemoryBytes,
                   operation: operation,
                   onCompletion: { _ in }, didRetire: { _ in })
    }

    /// A publisher checks cancellation immediately before its irreversible step.
    /// Once it succeeds, a racing cancellation must not turn success into failure.
    package func submitPublication(estimatedMemoryBytes: Int,
        operation: @escaping @Sendable () throws -> Void) throws -> EngineJobHandle<Void> {
        try submit(qos: .utility, dependencies: [], estimatedMemoryBytes: estimatedMemoryBytes,
                   publishes: true, operation: { try operation() })
    }

    func submit<Output: Sendable>(
        qos: EngineJobQoS = .utility,
        dependencies: [EngineJobDependency] = [],
        estimatedMemoryBytes: Int,
        publishes: Bool = false,
        operation: @escaping @Sendable () async throws -> Output,
        onCompletion: @escaping @Sendable (Result<Output, any Error>) async -> Void = { _ in },
        didRetire: @escaping @Sendable (Result<Output, any Error>) async -> Void = { _ in }
    ) throws -> EngineJobHandle<Output> {
        let result = EngineJobPromise<Output>()
        let completion = EngineJobPromise<Void>()

        lock.lock()
        defer { lock.unlock() }
        guard dependencies.count <= EngineJobSystemConfiguration.maximumDependenciesPerJob else {
            increment(&rejectedCount)
            throw EngineJobSystemError.tooManyDependencies(
                limit: EngineJobSystemConfiguration.maximumDependenciesPerJob)
        }
        guard estimatedMemoryBytes > 0,
              estimatedMemoryBytes <= configuration.maximumOutstandingMemoryBytes else {
            increment(&rejectedCount)
            throw EngineJobSystemError.invalidMemoryEstimate
        }
        guard !isShutDown else {
            increment(&rejectedCount)
            throw EngineJobSystemError.alreadyShutDown
        }
        guard dependencies.allSatisfy({ $0.systemIdentifier == systemIdentifier }) else {
            increment(&rejectedCount)
            throw EngineJobSystemError.foreignDependency
        }
        let queueLimit = qos == .userInitiated ? configuration.maximumQueuedJobs :
            configuration.maximumQueuedJobs - configuration.reservedUserInitiatedQueueSlots
        guard queue.count < queueLimit else {
            increment(&rejectedCount)
            throw EngineJobSystemError.queueFull(limit: queueLimit)
        }
        guard reservedMemoryBytes <= configuration.maximumOutstandingMemoryBytes - estimatedMemoryBytes else {
            increment(&rejectedCount)
            throw EngineJobSystemError.memoryBudgetFull(limit: configuration.maximumOutstandingMemoryBytes)
        }
        guard nextIdentifier < UInt64.max else {
            increment(&rejectedCount)
            throw EngineJobSystemError.identifierExhausted
        }

        let identifier = nextIdentifier
        nextIdentifier += 1
        let job = Job(identifier: identifier, dependencies: dependencies,
                      estimatedMemoryBytes: estimatedMemoryBytes,
                      enqueuedAt: clock.now, qos: qos, publishes: publishes,
                      operation: { try await operation() },
                      resolve: { outcome in
            switch outcome {
            case let .success(value):
                guard let output = value as? Output else {
                    let error = EngineJobSystemError.resultTypeMismatch
                    _ = result.resolve(.failure(error))
                    _ = completion.resolve(.failure(error))
                    return
                }
                _ = result.resolve(.success(output))
                _ = completion.resolve(.success(()))
            case let .failure(error):
                _ = result.resolve(.failure(error))
                _ = completion.resolve(.failure(error))
            }
        }, onCompletion: { outcome in
            switch outcome {
            case let .success(value):
                guard let output = value as? Output else {
                    await onCompletion(.failure(EngineJobSystemError.resultTypeMismatch))
                    return
                }
                await onCompletion(.success(output))
            case let .failure(error):
                await onCompletion(.failure(error))
            }
        }, didRetire: { outcome in
            switch outcome {
            case let .success(value):
                guard let output = value as? Output else {
                    await didRetire(.failure(EngineJobSystemError.resultTypeMismatch))
                    return
                }
                await didRetire(.success(output))
            case let .failure(error):
                await didRetire(.failure(error))
            }
        })
        queue[identifier] = job
        reservedMemoryBytes += estimatedMemoryBytes
        peakReservedMemoryBytes = max(peakReservedMemoryBytes, reservedMemoryBytes)
        increment(&submittedCount)
        peakQueueDepth = max(peakQueueDepth, queue.count)

        let handle = EngineJobHandle(identifier: identifier, systemIdentifier: systemIdentifier,
                                     result: result, completion: completion) {
            [weak self] identifier in
            if let self { self.cancel(identifier: identifier) }
        }
        // Completion publication and reverse-edge registration share the same lock.
        // A dependency cannot finish between this check and indexing its child.
        if let failed = failedDependency(of: job) {
            queue.removeValue(forKey: identifier)
            reservedMemoryBytes -= estimatedMemoryBytes
            increment(&failedCount)
            job.resolve(.failure(EngineJobSystemError.dependencyFailed(jobIdentifier: failed)))
        } else {
            var blocked = false
            for dependency in dependencies where dependency.completion.outcome == nil {
                dependents[dependency.identifier, default: []].insert(identifier)
                blocked = true
            }
            if !blocked { ready.insert(identifier, qos: job.qos) }
            scheduleLocked()
        }
        return handle
    }

    /// Closes admission, cancels queued work immediately, and requests cancellation of active jobs.
    /// A running operation must cooperate; it continues to own captured resources until return.
    public func stopAdmission() {
        stopAdmission(deferringCancellation: false)
    }

    /// Driver callbacks must close the same gate without running user cancellation
    /// handlers on the callback thread. Only the first close owns delivery.
    func stopAdmission(deferringCancellation: Bool) {
        let cancellation = synchronized { () -> (queued: [Job], active: [Task<Void, Never>])? in
            guard !isShutDown else { return nil }
            isShutDown = true
            let queued = Array(queue.values)
            queue.removeAll(keepingCapacity: false)
            dependents.removeAll(keepingCapacity: false)
            ready = ReadyJobs()
            for job in queued {
                increment(&cancelledCount)
                reservedMemoryBytes -= job.estimatedMemoryBytes
            }
            // Include cancellation delivery in the drain boundary even if jobs retire concurrently.
            runningCompletionGroup.enter()
            completionNotificationRegistrationCount += 1
            return (queued, Array(running.values))
        }
        guard let cancellation else { return }
        runningCompletionGroup.notify(queue: .global(qos: .utility)) { [signal = retirementSignal] in
            signal.complete()
        }
        let deliver: @Sendable () -> Void = { [runningCompletionGroup] in
            defer { runningCompletionGroup.leave() }
            // Task.cancel can synchronously execute the caller's cancellation handler.
            for task in cancellation.active { task.cancel() }
            for job in cancellation.queued { job.resolve(.failure(CancellationError())) }
        }
        if deferringCancellation {
            DispatchQueue.global(qos: .utility).async(execute: deliver)
        } else {
            deliver()
        }
    }

    // A closed scheduler cannot add more work to the group. Poll the group itself rather
    // than the metrics: the last job is removed before its retirement bookkeeping ends.
    var isRetired: Bool {
        synchronized { isShutDown && runningCompletionGroup.wait(timeout: .now()) == .success }
    }

    /// Closes admission, cancels queued work, and waits a bounded interval for all admitted work
    /// and its completion callbacks to retire. A timeout only reports unfinished jobs; it does not
    /// free them. Repeated waits share one completion observer and remove timed-out waiters.
    public func drain(timeout: TimeInterval) async -> EngineJobDrainResult {
        stopAdmission()
        switch await retirementSignal.wait(timeout: timeout) {
        case .completed: return .drained
        case .timedOut: return .timedOut(runningJobCount: metrics.runningJobCount)
        case .cancelled: return .cancelled
        case let .tooManyWaiters(limit): return .tooManyWaiters(limit: limit)
        }
    }

    /// Cancels queued and cooperative running work, then waits without a timeout.
    /// Long-running operations must check task cancellation at bounded intervals.
    /// Call shutdown from outside work submitted to this executor to avoid waiting on itself.
    @discardableResult
    public func shutdown() async -> Bool {
        stopAdmission()
        let signal = retirementSignal
        let waitTask = synchronized { () -> Task<Void, Never> in
            if let shutdownWaitTask { return shutdownWaitTask }
            let task = Task { await signal.waitForCompletion() }
            shutdownWaitTask = task
            return task
            }
        await waitTask.value
        return true
    }

    var pendingDrainWaiterCount: Int { retirementSignal.pendingWaiterCount }

    var drainCompletionObserverCount: Int {
        synchronized { completionNotificationRegistrationCount }
    }

    deinit {
        stopAdmission()
    }

    private func cancel(identifier: UInt64) {
        // Keep removed operations alive until after unlocking. Their captures may call
        // back into this executor when destroyed.
        var removed: [Job] = []
        let task = synchronized { () -> Task<Void, Never>? in
            guard !isShutDown else { return nil }
            if let job = removePending(identifier) {
                removed.append(job)
                increment(&cancelledCount)
                job.resolve(.failure(CancellationError()))
                failDescendants(of: identifier, removed: &removed)
                return nil
            }
            guard let task = running[identifier] else { return nil }
            runningCompletionGroup.enter()
            return task
        }
        withExtendedLifetime(removed) {}
        if let task {
            defer { runningCompletionGroup.leave() }
            task.cancel()
        }
    }

    // All pending index mutations run under lock. A job can only reference earlier IDs.
    private func failedDependency(of job: Job) -> UInt64? {
        job.dependencies.first {
            if case .failure? = $0.completion.outcome { return true }
            return false
        }?.identifier
    }

    private func removePending(_ identifier: UInt64) -> Job? {
        guard let job = queue.removeValue(forKey: identifier) else { return nil }
        ready.remove(identifier, qos: job.qos)
        for dependency in job.dependencies {
            let parent = dependency.identifier
            dependents[parent]?.remove(identifier)
            if dependents[parent]?.isEmpty == true { dependents.removeValue(forKey: parent) }
        }
        reservedMemoryBytes -= job.estimatedMemoryBytes
        return job
    }

    private func failDescendants(of identifier: UInt64, removed: inout [Job]) {
        // Collect only reachable jobs, iteratively even for a full-depth chain. Resolve
        // in submission order so a diamond reports the first declared failed parent.
        var affected = Set<UInt64>()
        var pending = [identifier]
        while let parent = pending.popLast() {
            guard let children = dependents.removeValue(forKey: parent) else { continue }
            for child in children where affected.insert(child).inserted {
                pending.append(child)
            }
        }
        for child in affected.sorted() {
            guard let job = removePending(child), let failed = failedDependency(of: job) else {
                preconditionFailure("Missing pending job or failed prerequisite")
            }
            removed.append(job)
            increment(&failedCount)
            job.resolve(.failure(EngineJobSystemError.dependencyFailed(jobIdentifier: failed)))
        }
    }

    /// The caller is already a running job. Borrow only idle capacity for
    /// its synchronous children, so ordinary dispatch and drain share one bound.
    func withPhysicsSlots<Output>(maximum: Int, step: (Int) throws -> Output) throws -> Output {
        let grant = synchronized { () -> Int? in
            guard !isShutDown else { return nil }
            guard maximum > 0 else { return 0 }
            let free = configuration.maximumConcurrentJobs - running.count - borrowedPhysicsSlots
            let count = min(maximum, free)
            borrowedPhysicsSlots += count
            return count
        }
        guard let count = grant else { throw CancellationError() }
        defer {
            if count > 0 {
                synchronized {
                    borrowedPhysicsSlots -= count
                    scheduleLocked()
                }
            }
        }
        try Task.checkCancellation()
        return try step(count)
    }

    private func scheduleLocked() {
        guard !isShutDown else { return }
        while running.count + borrowedPhysicsSlots < configuration.maximumConcurrentJobs,
              let identifier = ready.next(prioritized: configuration.prioritizesQoS) {
            // Transfer the reservation to runningMemory without changing the total.
            let job = queue.removeValue(forKey: identifier)!
            ready.remove(identifier, qos: job.qos)
            let queueWait = nanoseconds(job.enqueuedAt.duration(to: clock.now))
            cumulativeQueueWaitNanoseconds = saturatedAdd(cumulativeQueueWaitNanoseconds, queueWait)
            maximumQueueWaitNanoseconds = max(maximumQueueWaitNanoseconds, queueWait)
            runningCompletionGroup.enter()
            let completionGroup = runningCompletionGroup
            let timed = configuration.measuresExecutionTime
            let task = Task.detached(priority: job.qos.taskPriority) { [weak self] in
                let startedAt = timed ? ContinuousClock.now : nil
                let outcome: Result<any Sendable, any Error>
                do {
                    try Task.checkCancellation()
                    let value = try await job.operation()
                    if !job.publishes { try Task.checkCancellation() }
                    outcome = .success(value)
                } catch {
                    outcome = .failure(error)
                }
                let executionDuration = startedAt?.duration(to: .now)
                await job.onCompletion(outcome)
                if let self { self.finish(job, outcome: outcome, executionDuration: executionDuration) }
                else { job.resolve(outcome) }
                await job.didRetire(outcome)
                completionGroup.leave()
            }
            running[job.identifier] = task
            runningMemory[job.identifier] = job.estimatedMemoryBytes
        }
    }

    private func finish(_ job: Job, outcome: Result<any Sendable, any Error>, executionDuration: Duration?) {
        var removed: [Job] = []
        synchronized {
            let identifier = job.identifier
            if let executionDuration {
                let elapsed = nanoseconds(executionDuration)
                increment(&measuredExecutionCount)
                cumulativeExecutionNanoseconds = saturatedAdd(cumulativeExecutionNanoseconds, elapsed)
                maximumExecutionNanoseconds = max(maximumExecutionNanoseconds, elapsed)
            }
            job.resolve(outcome)
            running.removeValue(forKey: identifier)
            if let jobMemory = runningMemory.removeValue(forKey: identifier) {
                reservedMemoryBytes -= jobMemory
            }
            switch outcome {
            case .success:
                increment(&succeededCount)
                if let children = dependents.removeValue(forKey: identifier) {
                    for child in children {
                        if let waiting = queue[child],
                           waiting.dependencies.allSatisfy({ $0.completion.outcome != nil }) {
                            ready.insert(child, qos: waiting.qos)
                        }
                    }
                }
            case let .failure(error):
                if error is CancellationError {
                    increment(&cancelledCount)
                } else {
                    increment(&failedCount)
                }
                failDescendants(of: identifier, removed: &removed)
            }
            scheduleLocked()
        }
        withExtendedLifetime(removed) {}
    }

    private func synchronized<Value>(_ operation: () -> Value) -> Value {
        lock.lock()
        defer { lock.unlock() }
        return operation()
    }

    private func nanoseconds(_ duration: Duration) -> UInt64 {
        let components = duration.components
        guard components.seconds >= 0 else { return 0 }
        let seconds = UInt64(components.seconds)
        let whole = seconds.multipliedReportingOverflow(by: 1_000_000_000)
        guard !whole.overflow else { return .max }
        let fractional = UInt64(max(0, components.attoseconds)) / 1_000_000_000
        return saturatedAdd(whole.partialValue, fractional)
    }

    private func increment(_ value: inout UInt64) {
        if value < UInt64.max { value += 1 }
    }

    private func saturatedAdd(_ lhs: UInt64, _ rhs: UInt64) -> UInt64 {
        let result = lhs.addingReportingOverflow(rhs)
        return result.overflow ? .max : result.partialValue
    }
}

/// Indexed min-heap of submission IDs. An older job becoming ready takes precedence
/// over newer pending work. Cancellation removes its entry without leaving tombstones.
private struct ReadyJobs {
    private var all = ReadyJobHeap()
    private var background = ReadyJobHeap()
    private var utility = ReadyJobHeap()
    private var urgent = ReadyJobHeap()
    private var priorityDispatches = 0

    mutating func insert(_ id: UInt64, qos: EngineJobQoS) {
        all.insert(id)
        switch qos {
        case .background: background.insert(id)
        case .utility: utility.insert(id)
        case .userInitiated: urgent.insert(id)
        }
    }

    mutating func remove(_ id: UInt64, qos: EngineJobQoS) {
        all.remove(id)
        switch qos {
        case .background: background.remove(id)
        case .utility: utility.remove(id)
        case .userInitiated: urgent.remove(id)
        }
    }

    mutating func next(prioritized: Bool) -> UInt64? {
        guard let oldest = all.first else { return nil }
        guard prioritized else { return oldest }
        if priorityDispatches == 3 {
            priorityDispatches = 0
            return oldest
        }
        priorityDispatches += 1
        return urgent.first ?? utility.first ?? background.first
    }
}

private struct ReadyJobHeap {
    private var heap: [UInt64] = []
    private var positions: [UInt64: Int] = [:]
    var first: UInt64? { heap.first }

    mutating func insert(_ id: UInt64) {
        positions[id] = heap.count
        heap.append(id)
        siftUp(heap.count - 1)
    }

    mutating func remove(_ id: UInt64) {
        guard let index = positions.removeValue(forKey: id) else { return }
        let last = heap.removeLast()
        guard index < heap.count else { return }
        heap[index] = last
        positions[last] = index
        if index > 0, last < heap[(index - 1) / 2] {
            siftUp(index)
            return
        }
        var parent = index
        while 2 * parent + 1 < heap.count {
            var child = 2 * parent + 1
            if child + 1 < heap.count, heap[child + 1] < heap[child] { child += 1 }
            guard heap[child] < heap[parent] else { break }
            swap(parent, child)
            parent = child
        }
    }

    private mutating func siftUp(_ index: Int) {
        var child = index
        while child > 0 {
            let parent = (child - 1) / 2
            guard heap[child] < heap[parent] else { break }
            swap(child, parent)
            child = parent
        }
    }

    private mutating func swap(_ a: Int, _ b: Int) {
        heap.swapAt(a, b)
        positions[heap[a]] = a
        positions[heap[b]] = b
    }
}

/// One-shot completion shared by bounded job and frame drains. Each owner has its own signal.
package final class EngineRetirementSignal: @unchecked Sendable {
    package enum WaitResult: Equatable, Sendable {
        case completed
        case timedOut
        case cancelled
        case tooManyWaiters(Int)
    }

    static let maximumWaiters = 64

    private struct Waiter {
        let continuation: CheckedContinuation<WaitResult, Never>
        let timeout: DispatchSourceTimer
    }

    private let lock = NSLock()
    private var completed = false
    private var waiters: [UUID: Waiter] = [:]
    private var shutdownContinuation: CheckedContinuation<Void, Never>?

    package init() {}

    package var pendingWaiterCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return waiters.count
    }

    package func wait(timeout: TimeInterval) async -> WaitResult {
        let seconds = timeout.isFinite ? min(max(0, timeout), 60) : 0
        let identifier = UUID()
        let cancellation = EngineJobWaitCancellationFlag()
        let registerWaiter: () async -> WaitResult = {
            await withCheckedContinuation { continuation in
                self.register(identifier, cancellation: cancellation,
                              continuation: continuation, seconds: seconds)
            }
        }
        return await withTaskCancellationHandler {
            await registerWaiter()
        } onCancel: {
            cancellation.cancel()
            resolve(identifier, result: .cancelled)
        }
    }

    fileprivate func waitForCompletion() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if completed {
                lock.unlock()
                continuation.resume()
            } else {
                shutdownContinuation = continuation
                lock.unlock()
            }
        }
    }

    private func register(_ identifier: UUID,
                          cancellation: EngineJobWaitCancellationFlag,
                          continuation: CheckedContinuation<WaitResult, Never>,
                          seconds: TimeInterval) {
        lock.lock()
        if completed {
            lock.unlock()
            continuation.resume(returning: .completed)
            return
        }
        if cancellation.isCancelled {
            lock.unlock()
            continuation.resume(returning: .cancelled)
            return
        }
        guard waiters.count < Self.maximumWaiters else {
            lock.unlock()
            continuation.resume(returning: .tooManyWaiters(Self.maximumWaiters))
            return
        }
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.setEventHandler { [weak self] in self?.resolve(identifier, result: .timedOut) }
        timer.schedule(deadline: .now() + seconds)
        waiters[identifier] = Waiter(continuation: continuation, timeout: timer)
        timer.resume()
        lock.unlock()
    }

    package func complete() {
        lock.lock()
        guard !completed else {
            lock.unlock()
            return
        }
        completed = true
        let waiting = Array(waiters.values)
        waiters.removeAll(keepingCapacity: false)
        let shutdownWaiter = shutdownContinuation
        shutdownContinuation = nil
        lock.unlock()

        for waiter in waiting {
            waiter.timeout.cancel()
            waiter.continuation.resume(returning: .completed)
        }
        shutdownWaiter?.resume()
    }

    private func resolve(_ identifier: UUID, result: WaitResult) {
        lock.lock()
        guard let waiter = waiters.removeValue(forKey: identifier) else {
            lock.unlock()
            return
        }
        lock.unlock()
        waiter.timeout.cancel()
        waiter.continuation.resume(returning: result)
    }
}

fileprivate final class EngineJobPromise<Value: Sendable>: @unchecked Sendable {
    private static var maximumWaiters: Int { 64 }
    private let lock = NSLock()
    private var result: Result<Value, any Error>?
    private var waiters: [UUID: CheckedContinuation<Value, any Error>] = [:]

    var outcome: Result<Value, any Error>? {
        lock.lock()
        defer { lock.unlock() }
        return result
    }

    func value() async throws -> Value {
        let identifier = UUID()
        let cancellation = EngineJobWaitCancellationFlag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                register(identifier, cancellation: cancellation, continuation: continuation)
            }
        } onCancel: {
            cancellation.cancel()
            cancel(identifier)
        }
    }

    private func register(_ identifier: UUID,
                          cancellation: EngineJobWaitCancellationFlag,
                          continuation: CheckedContinuation<Value, any Error>) {
        lock.lock()
        if let result {
            lock.unlock()
            continuation.resume(with: result)
        } else if cancellation.isCancelled {
            lock.unlock()
            continuation.resume(throwing: CancellationError())
        } else if waiters.count >= Self.maximumWaiters {
            lock.unlock()
            continuation.resume(throwing: EngineJobSystemError.tooManyWaiters(
                limit: Self.maximumWaiters))
        } else {
            waiters[identifier] = continuation
            lock.unlock()
        }
    }

    private func cancel(_ identifier: UUID) {
        lock.lock()
        guard let continuation = waiters.removeValue(forKey: identifier) else {
            lock.unlock()
            return
        }
        lock.unlock()
        continuation.resume(throwing: CancellationError())
    }

    @discardableResult
    func resolve(_ result: Result<Value, any Error>) -> Bool {
        lock.lock()
        guard case nil = self.result else {
            lock.unlock()
            return false
        }
        self.result = result
        let continuations = Array(waiters.values)
        waiters.removeAll(keepingCapacity: false)
        lock.unlock()
        for continuation in continuations { continuation.resume(with: result) }
        return true
    }
}

private final class EngineJobWaitCancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }
}
