import Foundation
import AegisCore

enum NativeHostShutdownResult: Equatable, Sendable {
    case waitingForFrames(NativeFrameSubmissionMetrics)
    case waitingForJobs(runningJobCount: Int, metrics: EngineJobSystemMetrics?)
    case stopped(releasedResourceCount: Int, frames: NativeFrameSubmissionMetrics,
                 jobs: EngineJobSystemMetrics?)
}

/// Coordinates one native session's teardown. The view and its frames, runtime jobs, subsystem
/// graph, and registered resources all remain owned until their corresponding work retires.
@MainActor
final class NativeHostLifecycle {
    let runtime: EngineRuntime
    let submissions: NativeFrameSubmissions
    private var shutdownReport: EngineRuntimeShutdownReport?

    private var completedShutdown: NativeHostShutdownResult? {
        shutdownReport.map {
            .stopped(releasedResourceCount: $0.releasedResourceCount,
                     frames: submissions.metrics, jobs: runtime.jobMetrics)
        }
    }

    init(runtime: EngineRuntime, maximumFramesInFlight: Int = NativeFrameSubmissions.capacity) {
        self.runtime = runtime
        submissions = NativeFrameSubmissions(maximumInFlight: maximumFramesInFlight)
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
        let framesRetired = await submissions.waitForRetirement(timeout: timeout)
        if let completedShutdown { return completedShutdown }
        guard framesRetired else {
            return .waitingForFrames(submissions.metrics)
        }

        let drain = await runtime.shutdownAndDrain(timeout: timeout)
        if let completedShutdown { return completedShutdown }
        switch drain {
        case .drained:
            let report = runtime.shutdown()
            guard report.completed else {
                return .waitingForJobs(runningJobCount: runtime.jobMetrics?.runningJobCount ?? 0,
                                       metrics: runtime.jobMetrics)
            }
            shutdownReport = report
            return .stopped(releasedResourceCount: report.releasedResourceCount,
                            frames: submissions.metrics, jobs: runtime.jobMetrics)
        case let .timedOut(runningJobCount):
            return .waitingForJobs(runningJobCount: runningJobCount, metrics: runtime.jobMetrics)
        case .cancelled, .tooManyWaiters:
            return .waitingForJobs(runningJobCount: runtime.jobMetrics?.runningJobCount ?? 0,
                                   metrics: runtime.jobMetrics)
        }
    }
}
