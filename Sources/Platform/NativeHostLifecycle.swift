import Foundation
import AegisCore

enum NativeHostShutdownResult: Equatable, Sendable {
    case waitingForFrames(NativeFrameSubmissionMetrics)
    case waitingForJobs(runningJobCount: Int, metrics: EngineJobSystemMetrics?)
    case stopped(releasedResourceCount: Int, frames: NativeFrameSubmissionMetrics,
                 jobs: EngineJobSystemMetrics?)
}

/// One local observation. A timeout is evidence of an unfinished wait,
/// not proof of a hung driver. Do not include labels or native errors.
struct NativeHostShutdownReceipt: Encodable, Equatable, Sendable {
    enum Stage: String, Encodable, Sendable {
        case frames, frameCallback, checkpoint, jobs, stopped
    }

    let schemaVersion = 1
    let stage: Stage
    let wait: EngineRuntimeFaultReceipt.DrainOutcome
    let pendingFrames: Int
    let runningJobs: Int
    let queuedJobs: Int
    let registeredResources: Int
    let observedGPUFailure: Bool
    let runtimeFault: EngineRuntimeFaultReceipt?
}

/// Coordinates one native session's teardown. The view and its frames, runtime jobs, subsystem
/// graph, and registered resources all remain owned until their corresponding work retires.
@MainActor
final class NativeHostLifecycle {
    let runtime: EngineRuntime
    let submissions: NativeFrameSubmissions
    private var shutdownReport: EngineRuntimeShutdownReport?
    private(set) var shutdownReceipt: NativeHostShutdownReceipt?

    /// Also used by the street host, whose AppKit stop loop polls in common
    /// modes. Polling has no async waiter and therefore no timeout outcome.
    func observeShutdown(_ stage: NativeHostShutdownReceipt.Stage,
                         wait: EngineRuntimeFaultReceipt.DrainOutcome = .notObserved) {
        guard shutdownReceipt?.stage != .stopped else { return }
        let jobs = runtime.jobMetrics
        shutdownReceipt = NativeHostShutdownReceipt(
            stage: stage, wait: wait, pendingFrames: submissions.pending,
            runningJobs: jobs?.runningJobCount ?? 0, queuedJobs: jobs?.queuedJobCount ?? 0,
            registeredResources: runtime.ownedResourceCount, observedGPUFailure: submissions.hasGPUFailure,
            runtimeFault: runtime.faultReceipt)
    }

    /// Called at the existing backoff interval and once at the end of a faulted session.
    func reportShutdownObservation() {
        guard let receipt = shutdownReceipt,
              receipt.stage != .stopped || receipt.runtimeFault != nil || receipt.observedGPUFailure,
              let bytes = try? JSONEncoder().encode(receipt) else { return }
        print("Native shutdown receipt: \(String(decoding: bytes, as: UTF8.self))")
    }

    private var completedShutdown: NativeHostShutdownResult? {
        shutdownReport.map {
            .stopped(releasedResourceCount: $0.releasedResourceCount,
                     frames: submissions.metrics, jobs: runtime.jobMetrics)
        }
    }

    init(runtime: EngineRuntime, maximumFramesInFlight: Int = NativeFrameSubmissions.capacity) {
        self.runtime = runtime
        submissions = NativeFrameSubmissions(maximumInFlight: maximumFramesInFlight) { [weak runtime] in
            runtime?.containFaultFromCompletion(.init(domain: .rendering, cause: .commandFailed))
        }
    }

    func start() throws {
        try runtime.start()
    }

    /// Frame admission closes first. Then the runtime rejects new jobs and requests cancellation.
    func stopAdmission() {
        submissions.close()
        runtime.stopAdmission()
    }

    /// Performs one bounded drain pass. Call again after a timeout to report progress without
    /// releasing resources that are still referenced by an unfinished GPU command or job.
    func shutdown(timeout: TimeInterval) async -> NativeHostShutdownResult {
        stopAdmission()

        // A concurrent caller may finish teardown at either main-actor suspension point.
        if let completedShutdown { return completedShutdown }
        let frames = await submissions.retirementResult(timeout: timeout)
        if let completedShutdown { return completedShutdown }
        if frames != .completed {
            switch frames {
            case .timedOut: observeShutdown(.frames, wait: .timedOut)
            case .cancelled: observeShutdown(.frames, wait: .cancelled)
            case .tooManyWaiters: observeShutdown(.frames, wait: .tooManyWaiters)
            case .completed, nil: observeShutdown(.frames)
            }
            return .waitingForFrames(submissions.metrics)
        }

        let drain = await runtime.shutdownAndDrain(timeout: timeout)
        if let completedShutdown { return completedShutdown }
        switch drain {
        case .drained:
            let report = runtime.shutdown()
            guard report.completed else {
                observeShutdown(.jobs)
                return .waitingForJobs(runningJobCount: runtime.jobMetrics?.runningJobCount ?? 0,
                                       metrics: runtime.jobMetrics)
            }
            shutdownReport = report
            observeShutdown(.stopped, wait: .drained)
            return .stopped(releasedResourceCount: report.releasedResourceCount,
                            frames: submissions.metrics, jobs: runtime.jobMetrics)
        case let .timedOut(runningJobCount):
            observeShutdown(.jobs, wait: .timedOut)
            return .waitingForJobs(runningJobCount: runningJobCount, metrics: runtime.jobMetrics)
        case .cancelled, .tooManyWaiters:
            observeShutdown(.jobs, wait: drain == .cancelled ? .cancelled : .tooManyWaiters)
            return .waitingForJobs(runningJobCount: runtime.jobMetrics?.runningJobCount ?? 0,
                                   metrics: runtime.jobMetrics)
        }
    }
}
