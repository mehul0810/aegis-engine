import AegisCore
import Dispatch
import Metal
import os

/// Opt-in, serial execution of the existing opaque snapshot and resolve.
/// Encode and wait on the renderer's executor. Keep the generation and output
/// exclusive through completion, including when abandoning a submission.
@available(macOS 26.0, *)
package final class Metal4SnapshotGraph {
    package enum Failure: Error, Equatable {
        case unsupported, invalid, gpu, rejected, timeout
    }

    // Store the device verdict separately from the injected diagnostic refusal.
    // Neither may return a failed allocator or constants to the scheduler.
    final class Feedback: Sendable {
        private let result = OSAllocatedUnfairLock<Result<Double, Failure>?>(initialState: nil)
        private let accept: @Sendable () -> Bool

        init(accept: @escaping @Sendable () -> Bool) { self.accept = accept }

        func record(succeeded: Bool, milliseconds: Double) -> Bool {
            let value: Result<Double, Failure>
            if !succeeded || !milliseconds.isFinite || milliseconds <= 0 {
                value = .failure(.gpu)
            } else if !accept() {
                value = .failure(.rejected)
            } else {
                value = .success(milliseconds)
            }
            result.withLock { $0 = value }
            if case .success = value { return true }
            return false
        }

        var outcome: Result<Double, Failure>? { result.withLock { $0 } }
    }

    package final class Submission {
        package let statistics: SceneSnapshotRenderStatistics
        package let reusedStorage: Bool
        private let waitForFeedback: (DispatchTime) -> Bool
        private weak var scheduler: Metal4FrameScheduler?
        private let feedback: Feedback
        private var expired = false

        fileprivate init(frame: Metal4Frame, scheduler: Metal4FrameScheduler, feedback: Feedback,
                         statistics: SceneSnapshotRenderStatistics) {
            waitForFeedback = frame.graphWaiter()
            self.scheduler = scheduler
            self.feedback = feedback
            self.statistics = statistics
            reusedStorage = frame.reusedAllocators == 1 && frame.reusedConstants == 1
        }

        /// Offscreen readback only. A timeout never permits use of the image,
        /// even if feedback subsequently arrives and retires the resources.
        package func wait() throws -> Double { try wait(until: .now() + .seconds(3)) }

        func wait(until deadline: DispatchTime) throws -> Double {
            guard !expired else { throw Failure.timeout }
            guard waitForFeedback(deadline) else {
                expired = true
                scheduler?.stopAdmission()
                throw Failure.timeout
            }
            guard let outcome = feedback.outcome else { throw Failure.gpu }
            return try outcome.get()
        }
    }

    private let renderer: SceneSnapshotRenderer
    private let scheduler: Metal4FrameScheduler
    private let sampler: (any MTLSamplerState)?
    private let accept: @Sendable () -> Bool

    deinit { scheduler.stopAdmission() }

    package var status: Metal4FrameScheduler.Status { scheduler.status }
    package func stopAdmission() { scheduler.stopAdmission() }

    package convenience init(renderer: SceneSnapshotRenderer, rejectFeedback: Bool = false) throws {
        try self.init(renderer: renderer, accept: { !rejectFeedback })
    }

    init(renderer: SceneSnapshotRenderer, accept: @escaping @Sendable () -> Bool) throws {
        self.renderer = renderer
        self.accept = accept
        sampler = try renderer.makeGraphSampler()
        scheduler = try Metal4FrameScheduler(device: renderer.device, maximumFrames: 1)
    }

    package func submit(snapshot: RenderSceneSnapshot, viewIdentifier: SceneRenderIdentifier,
                        renderTargets: SceneSnapshotRenderTargetSet, to output: any MTLTexture,
                        clearColor: MTLClearColor) throws -> Submission {
        // Only standalone shared readback destinations are supported. A view,
        // buffer-backed texture or another heap member could alias a target.
        guard renderTargets.device === renderer.device, output.device === renderer.device,
              renderTargets.colorPixelFormat == renderer.colorPixelFormat,
              renderTargets.renderGraphSchedule.queuePolicy == .single,
              renderTargets.acceptsPresentationTexture(output), output.storageMode == .shared,
              output.parent == nil, output.buffer == nil, output.heap == nil,
              [clearColor.red, clearColor.green, clearColor.blue, clearColor.alpha]
                .allSatisfy({ (0...1).contains($0) }) else { throw Failure.invalid }
        let frame = try scheduler.begin()
        let feedback = Feedback(accept: accept)
        let statistics = try renderer.encodeMetal4Graph(
            snapshot: snapshot, viewIdentifier: viewIdentifier, sampler: sampler, frame: frame,
            targets: renderTargets, output: output, clearColor: clearColor, feedback: feedback
        )
        return Submission(frame: frame, scheduler: scheduler, feedback: feedback, statistics: statistics)
    }
}
