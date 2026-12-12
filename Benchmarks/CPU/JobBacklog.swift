import Foundation

// Only the serial benchmark producer submits jobs. The instrumented copy of submit
// writes this value while holding the scheduler lock, before returning to that producer.
nonisolated(unsafe) var submitLockNS: UInt64 = 0

private actor Gate {
    private var released = false
    private var waiter: CheckedContinuation<Void, Never>?

    func wait() async {
        if !released { await withCheckedContinuation { waiter = $0 } }
    }

    func open() {
        released = true
        waiter?.resume()
        waiter = nil
    }
}

private func distribution(_ values: [UInt64]) -> [UInt64] {
    let sorted = values.sorted()
    return [50, 95, 99].map { sorted[($0 * sorted.count - 1) / 100] }
}

private func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

@main struct JobBacklog {
    static func main() async throws {
        print("scenario,size,repeat,success,cancelled,checksum,submit_p50,submit_p95,submit_p99,lock_p50,lock_p95,lock_p99,ready_p50,ready_p95,ready_p99,cancel_total,drain_total,execution_count,execution_sum,execution_max")
        for size in [64, 1024, 4096] {
            for scenario in ["blocked", "fanout", "cancel", "mixed"] {
                for trial in 1...5 {
                    try await run(size: size, scenario: scenario, trial: trial)
                }
            }
        }
    }

    static func run(size: Int, scenario: String, trial: Int) async throws {
        var configuration = EngineJobSystemConfiguration(
            maximumConcurrentJobs: 2, maximumQueuedJobs: size + 32)!
        configuration.measuresExecutionTime = ProcessInfo.processInfo.environment["AEGIS_JOB_TIMING"] == "1"
        let system = EngineJobSystem(configuration: configuration)
        let gate = Gate()
        let root = try system.submit(estimatedMemoryBytes: 1) { await gate.wait() }
        var blocked = [EngineJobHandle<Int>]()
        var submit = [UInt64](), lock = [UInt64](), ready = [UInt64]()
        let priorities: [EngineJobQoS] = [.background, .utility, .userInitiated]
        for i in 0..<size {
            let priority = scenario == "mixed" ? priorities[i % 3] : .utility
            let dependency = scenario == "blocked" && i > 0 ? blocked[i-1].dependency : root.dependency
            let start = now()
            let handle = try system.submit(qos: priority, dependencies: [dependency],
                                           estimatedMemoryBytes: 1) { i + 1 }
            submit.append(now() - start)
            lock.append(submitLockNS)
            blocked.append(handle)
        }
        var checksum = 0
        for i in 0..<32 {
            let start = now()
            let job = try system.submit(qos: .userInitiated, estimatedMemoryBytes: 1) { i }
            ready.append(now() - start)
            checksum += try await job.value()
        }
        let cancelStart = now()
        if scenario == "cancel" {
            for i in stride(from: 0, to: size, by: 2) { blocked[i].cancel() }
        }
        let cancelNS = now() - cancelStart
        let drainStart = now()
        await gate.open()
        try await root.value()
        var cancelled = 0
        for (i, job) in blocked.enumerated() {
            do { checksum += try await job.value() }
            catch is CancellationError where scenario == "cancel" && i % 2 == 0 { cancelled += 1 }
        }
        await system.shutdown()
        let drainNS = now() - drainStart
        let metrics = system.metrics
        precondition(cancelled == (scenario == "cancel" ? size / 2 : 0))
        precondition(checksum == 496 + size * (size + 1) / 2 - cancelled * cancelled)
        precondition(metrics.succeededCount == UInt64(size + 33 - cancelled))
        precondition(metrics.cancelledCount == UInt64(cancelled) && metrics.reservedMemoryBytes == 0)
        precondition(metrics.measuredExecutionCount == (configuration.measuresExecutionTime ? metrics.succeededCount : 0))
        precondition(metrics.cumulativeExecutionNanoseconds >= metrics.maximumExecutionNanoseconds)
        let times = distribution(submit) + distribution(lock) + distribution(ready) + [cancelNS, drainNS]
        print("\(scenario),\(size),\(trial),\(metrics.succeededCount),\(cancelled),\(checksum)," +
              times.map(String.init).joined(separator: ",") +
              ",\(metrics.measuredExecutionCount),\(metrics.cumulativeExecutionNanoseconds),\(metrics.maximumExecutionNanoseconds)")
    }
}
