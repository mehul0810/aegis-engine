import Foundation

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

    public let maximumConcurrentJobs: Int
    public let maximumQueuedJobs: Int

    public init?(maximumConcurrentJobs: Int, maximumQueuedJobs: Int,
                 activeProcessorCount: Int = ProcessInfo.processInfo.activeProcessorCount) {
        guard activeProcessorCount > 0,
              (1...min(Self.maximumWorkerCountLimit, activeProcessorCount)).contains(maximumConcurrentJobs),
              (1...Self.maximumPendingQueueLimit).contains(maximumQueuedJobs) else { return nil }
        self.maximumConcurrentJobs = maximumConcurrentJobs
        self.maximumQueuedJobs = maximumQueuedJobs
    }

    /// Uses a conservative worker count and a caller-owned queue bound.
    public static func recommended(maximumConcurrentJobs: Int? = nil,
                                   maximumQueuedJobs: Int) -> EngineJobSystemConfiguration? {
        let processors = ProcessInfo.processInfo.activeProcessorCount
        let requested = maximumConcurrentJobs ?? min(processors, 4)
        return EngineJobSystemConfiguration(maximumConcurrentJobs: min(requested, min(processors, Self.maximumWorkerCountLimit)),
                                            maximumQueuedJobs: maximumQueuedJobs,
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

    /// Requests cancellation. Running work must cooperate; queued work is removed immediately.
    public func cancel() {
        cancelOperation(identifier)
    }
}

/// A bounded asynchronous executor. Queue limits cover pending work, while active work is
/// separately limited by the configured worker budget. Dependencies must refer to existing jobs.
/// Completed jobs are retained only by their handles, so scheduler bookkeeping stays bounded.
public final class EngineJobSystem: @unchecked Sendable {
    private struct Job {
        let identifier: UInt64
        let dependencies: [EngineJobDependency]
        let enqueuedAt: ContinuousClock.Instant
        let qos: EngineJobQoS
        let operation: @Sendable () async throws -> any Sendable
        let resolve: @Sendable (Result<any Sendable, any Error>) -> Void
    }

    private let lock = NSLock()
    private let clock = ContinuousClock()
    private let systemIdentifier = UUID()
    private let configuration: EngineJobSystemConfiguration
    private var nextIdentifier: UInt64 = 1
    private var queue: [Job] = []
    private var running: [UInt64: Task<Void, Never>] = [:]
    private var isShutDown = false
    private var submittedCount: UInt64 = 0
    private var succeededCount: UInt64 = 0
    private var failedCount: UInt64 = 0
    private var cancelledCount: UInt64 = 0
    private var rejectedCount: UInt64 = 0
    private var peakQueueDepth = 0
    private var cumulativeQueueWaitNanoseconds: UInt64 = 0
    private var maximumQueueWaitNanoseconds: UInt64 = 0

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
                                  maximumQueueWaitNanoseconds: maximumQueueWaitNanoseconds)
        }
    }

    /// Admits a job or fails immediately when the pending queue is full or shut down.
    /// Ready jobs preserve submission order; jobs with unresolved dependencies yield to later
    /// independent work. A failed dependency prevents the dependent operation from running.
    public func submit<Output: Sendable>(
        qos: EngineJobQoS = .utility,
        dependencies: [EngineJobDependency] = [],
        operation: @escaping @Sendable () async throws -> Output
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
        guard !isShutDown else {
            increment(&rejectedCount)
            throw EngineJobSystemError.alreadyShutDown
        }
        guard dependencies.allSatisfy({ $0.systemIdentifier == systemIdentifier }) else {
            increment(&rejectedCount)
            throw EngineJobSystemError.foreignDependency
        }
        guard queue.count < configuration.maximumQueuedJobs else {
            increment(&rejectedCount)
            throw EngineJobSystemError.queueFull(limit: configuration.maximumQueuedJobs)
        }
        guard nextIdentifier < UInt64.max else {
            increment(&rejectedCount)
            throw EngineJobSystemError.identifierExhausted
        }

        let identifier = nextIdentifier
        nextIdentifier += 1
        let job = Job(identifier: identifier, dependencies: dependencies, enqueuedAt: clock.now, qos: qos,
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
        })
        queue.append(job)
        increment(&submittedCount)
        peakQueueDepth = max(peakQueueDepth, queue.count)

        let handle = EngineJobHandle(identifier: identifier, systemIdentifier: systemIdentifier,
                                     result: result, completion: completion) {
            [weak self] identifier in
            if let self { self.cancel(identifier: identifier) }
        }
        scheduleLocked()
        return handle
    }

    /// Cancels queued jobs immediately and waits for running jobs to return after cancellation.
    /// Long-running operations must check task cancellation at bounded intervals.
    /// Call shutdown from outside work submitted to this executor to avoid waiting on itself.
    public func shutdown() async {
        let tasks: [Task<Void, Never>] = synchronized {
            if !isShutDown {
                isShutDown = true
                let queued = queue
                queue.removeAll(keepingCapacity: false)
                for job in queued {
                    job.resolve(.failure(CancellationError()))
                    increment(&cancelledCount)
                }
                for task in running.values { task.cancel() }
            }
            return Array(running.values)
        }
        for task in tasks { await task.value }
    }

    deinit {
        let tasks: [Task<Void, Never>] = synchronized {
            isShutDown = true
            let queued = queue
            queue.removeAll(keepingCapacity: false)
            for job in queued {
                job.resolve(.failure(CancellationError()))
                increment(&cancelledCount)
            }
            let tasks = Array(running.values)
            for task in tasks { task.cancel() }
            return tasks
        }
        withExtendedLifetime(tasks) {}
    }

    private func cancel(identifier: UInt64) {
        synchronized {
            if let index = queue.firstIndex(where: { $0.identifier == identifier }) {
                let job = queue.remove(at: index)
                job.resolve(.failure(CancellationError()))
                increment(&cancelledCount)
                scheduleLocked()
            } else {
                running[identifier]?.cancel()
            }
        }
    }

    /// Must be called with `lock` held. It starts only jobs whose dependencies are complete.
    private func scheduleLocked() {
        guard !isShutDown else { return }
        var index = 0
        while index < queue.count {
            let job = queue[index]
            if let failed = job.dependencies.first(where: { dependency in
                if case .failure? = dependency.completion.outcome { return true }
                return false
            }) {
                queue.remove(at: index)
                job.resolve(.failure(EngineJobSystemError.dependencyFailed(jobIdentifier: failed.identifier)))
                increment(&failedCount)
            } else {
                index += 1
            }
        }

        while running.count < configuration.maximumConcurrentJobs,
              let readyIndex = queue.firstIndex(where: { job in
                  job.dependencies.allSatisfy { dependency in
                      if case .success? = dependency.completion.outcome { return true }
                      return false
                  }
              }) {
            let job = queue.remove(at: readyIndex)
            let queueWait = nanoseconds(job.enqueuedAt.duration(to: clock.now))
            cumulativeQueueWaitNanoseconds = saturatedAdd(cumulativeQueueWaitNanoseconds, queueWait)
            maximumQueueWaitNanoseconds = max(maximumQueueWaitNanoseconds, queueWait)
            let task = Task.detached(priority: job.qos.taskPriority) { [weak self] in
                let outcome: Result<any Sendable, any Error>
                do {
                    try Task.checkCancellation()
                    let value = try await job.operation()
                    try Task.checkCancellation()
                    outcome = .success(value)
                } catch {
                    outcome = .failure(error)
                }
                job.resolve(outcome)
                if let self { self.finish(identifier: job.identifier, outcome: outcome) }
            }
            running[job.identifier] = task
        }
    }

    private func finish(identifier: UInt64, outcome: Result<any Sendable, any Error>) {
        synchronized {
            guard running.removeValue(forKey: identifier) != nil else { return }
            switch outcome {
            case .success:
                increment(&succeededCount)
            case let .failure(error):
                if error is CancellationError {
                    increment(&cancelledCount)
                } else {
                    increment(&failedCount)
                }
            }
            scheduleLocked()
        }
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

fileprivate final class EngineJobPromise<Value: Sendable>: @unchecked Sendable {
    private static var maximumWaiters: Int { 64 }
    private let lock = NSLock()
    private var result: Result<Value, any Error>?
    private var waiters: [CheckedContinuation<Value, any Error>] = []

    var outcome: Result<Value, any Error>? {
        lock.lock()
        defer { lock.unlock() }
        return result
    }

    func value() async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if let result {
                lock.unlock()
                continuation.resume(with: result)
            } else if waiters.count >= Self.maximumWaiters {
                lock.unlock()
                continuation.resume(throwing: EngineJobSystemError.tooManyWaiters(
                    limit: Self.maximumWaiters))
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
        }
    }

    @discardableResult
    func resolve(_ result: Result<Value, any Error>) -> Bool {
        lock.lock()
        guard case nil = self.result else {
            lock.unlock()
            return false
        }
        self.result = result
        let continuations = waiters
        waiters.removeAll(keepingCapacity: false)
        lock.unlock()
        for continuation in continuations { continuation.resume(with: result) }
        return true
    }
}
